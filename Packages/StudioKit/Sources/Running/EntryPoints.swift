import Environments
import Foundation

/// A place in a source file that can be run by itself: a program's `main`, a test, a benchmark or a Makefile
/// target. The editor marks it in the gutter with Run, Debug and Profile.
public struct EntryPoint: Hashable, Sendable {
    public enum Kind: Hashable, Sendable {
        case main, test, benchmark, target
    }

    public enum Language: Hashable, Sendable {
        case go, python, rust, c, make, dart, swift, javascript, csharp, java, kotlin, shell
    }

    /// One-based.
    public let line: Int
    public let kind: Kind
    /// The function's or target's name: `TestParse`, `main`, `build`…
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
        if isMakefile(fileName) { return make(lines) }
        switch (fileName as NSString).pathExtension.lowercased() {
        case "go": return go(lines, isTestFile: fileName.hasSuffix("_test.go"))
        case "py": return python(lines, isTestFile: isPythonTest(fileName))
        case "rs": return rust(lines)
        case "c", "cc", "cpp", "cxx", "m", "mm": return c(lines)
        case "dart": return dart(lines, isTestFile: fileName.hasSuffix("_test.dart"))
        case "swift" where fileName != "Package.swift": return swift(lines, fileName: fileName)
        case "js", "mjs", "cjs", "ts", "mts", "cts": return javaScript(lines, fileName: fileName)
        case "cs": return csharp(lines, fileName: fileName)
        case "java": return java(lines, fileName: fileName)
        case "kt": return kotlin(lines, fileName: fileName)
        case "sh", "bash", "zsh", "ksh": return shell(lines, fileName: fileName)
        // A script without an extension says what it is in its first line, as `scripts/deploy` does.
        case "" where isShellScript(lines.first ?? ""): return shell(lines, fileName: fileName)
        default: return []
        }
    }

    /// A first line naming a shell: `#!/bin/bash`, `#!/usr/bin/env zsh`, `#!/bin/sh -e`.
    static func isShellScript(_ firstLine: String) -> Bool {
        firstLine.firstMatch(of: /^#!\s*\S*\b(?:env\s+(?:-\S+\s+)*)?(?:ba|z|k|da|fi)?sh\b/) != nil
    }

    /// A shell script is run as a whole: one entry on its first line — the shebang's, else the first command's.
    private static func shell(_ lines: [String], fileName: String) -> [EntryPoint] {
        let first = lines.firstIndex { line in
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            return trimmed.hasPrefix("#!") || (!trimmed.isEmpty && !trimmed.hasPrefix("#"))
        } ?? 0
        return [EntryPoint(line: first + 1, kind: .main, name: fileName, language: .shell)]
    }

    /// `Makefile`, `makefile`, `GNUmakefile` and included `*.mk` files.
    public static func isMakefile(_ fileName: String) -> Bool {
        ["Makefile", "makefile", "GNUmakefile"].contains(fileName) || (fileName as NSString).pathExtension.lowercased() == "mk"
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

    /// pytest's test files: `test_*.py` and `*_test.py`.
    static func isPythonTest(_ fileName: String) -> Bool {
        fileName.hasSuffix(".py") && (fileName.hasPrefix("test_") || fileName.hasSuffix("_test.py"))
    }

    /// `if __name__ == "__main__":`, and in a test file pytest's tests: `def test_…` at the top and in `Test…`
    /// classes, named as pytest takes them (`TestCart::test_total`).
    private static func python(_ lines: [String], isTestFile: Bool) -> [EntryPoint] {
        var found: [EntryPoint] = []
        var testClass: String?
        for (index, line) in lines.enumerated() {
            if line.firstMatch(of: /^if\s+__name__\s*==\s*["']__main__["']\s*:/) != nil {
                found.append(EntryPoint(line: index + 1, kind: .main, name: "__main__", language: .python))
                continue
            }
            guard isTestFile else { continue }
            if let match = line.firstMatch(of: /^class\s+(Test\w*)\s*[(:]/) {
                testClass = String(match.1)
            } else if let match = line.firstMatch(of: /^(?:async\s+)?def\s+(test\w*)\s*\(/) {
                testClass = nil
                found.append(EntryPoint(line: index + 1, kind: .test, name: String(match.1), language: .python))
            } else if let testClass, let match = line.firstMatch(of: /^\s+(?:async\s+)?def\s+(test\w*)\s*\(/) {
                found.append(EntryPoint(line: index + 1, kind: .test, name: testClass + "::" + String(match.1), language: .python))
            } else if line.first.map({ !$0.isWhitespace && $0 != "#" && $0 != "@" && $0 != ")" }) == true {
                testClass = nil
            }
        }
        return found
    }

    private static func rust(_ lines: [String]) -> [EntryPoint] {
        var found: [EntryPoint] = []
        var testAttribute = false
        for (index, line) in lines.enumerated() {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("#[test]") || trimmed.hasPrefix("#[tokio::test") { testAttribute = true; continue }
            // `async fn main` under `#[tokio::main]` is a main too.
            if line.firstMatch(of: /^(?:pub\s+)?(?:async\s+)?fn main\s*\(/) != nil {
                found.append(EntryPoint(line: index + 1, kind: .main, name: "main", language: .rust))
            } else if testAttribute, let match = trimmed.firstMatch(of: /^(?:pub\s+)?(?:async\s+)?fn (\w+)/) {
                found.append(EntryPoint(line: index + 1, kind: .test, name: String(match.1), language: .rust))
            }
            if !trimmed.hasPrefix("#") && !trimmed.isEmpty { testAttribute = false }
        }
        return found
    }

    /// A Swift program's start — `@main`, or `main.swift`'s top-level code — and its tests: XCTest's `test…`
    /// methods (`Class/test`) and Swift Testing's `@Test` functions.
    private static func swift(_ lines: [String], fileName: String) -> [EntryPoint] {
        var found: [EntryPoint] = []
        var testCase: String?
        var marked = false
        let main = /^@main\b/
        let testClass = /^(?:final\s+)?class\s+(\w+)\s*:\s*(?:\w+\s*,\s*)*XCTestCase\b/
        let testMethod = /^\s+(?:@\w+\s+)*func\s+(test\w*)\s*\(\s*\)/
        let inlineTest = /\bfunc\s+(\w+)\s*\(/
        let markedTest = /^(?:@\w+(?:\([^)]*\))?\s+)*(?:\w+\s+)*func\s+(\w+)\s*\(/
        for (index, line) in lines.enumerated() {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if line.firstMatch(of: main) != nil {
                found.append(EntryPoint(line: index + 1, kind: .main, name: "main", language: .swift))
            } else if let match = line.firstMatch(of: testClass) {
                testCase = String(match.1)
            } else if let testCase, let match = line.firstMatch(of: testMethod) {
                found.append(EntryPoint(line: index + 1, kind: .test, name: "\(testCase)/\(match.1)", language: .swift))
            } else if trimmed.hasPrefix("@Test") {
                if let match = trimmed.firstMatch(of: inlineTest) {
                    found.append(EntryPoint(line: index + 1, kind: .test, name: String(match.1), language: .swift))
                } else {
                    marked = true
                    continue
                }
            } else if marked, let match = trimmed.firstMatch(of: markedTest) {
                found.append(EntryPoint(line: index, kind: .test, name: String(match.1), language: .swift))
            }
            if !trimmed.isEmpty && !trimmed.hasPrefix("@") { marked = false }
        }
        if fileName == "main.swift", !found.contains(where: { $0.kind == .main }),
           let first = lines.firstIndex(where: { let t = $0.trimmingCharacters(in: .whitespaces); return !t.isEmpty && !t.hasPrefix("//") && !t.hasPrefix("import ") }) {
            found.insert(EntryPoint(line: first + 1, kind: .main, name: "main", language: .swift), at: 0)
        }
        return found
    }

    /// A JavaScript or TypeScript file as a program Node runs, from its first line of code; tests (`*.test.ts`,
    /// `*.spec.js`) and declarations are left to their runners.
    /// A JavaScript or TypeScript test file by its name: `*.test.ts`, `*.spec.js`…
    public static func isJavaScriptTest(_ fileName: String) -> Bool {
        let lower = fileName.lowercased()
        return lower.contains(".test.") || lower.contains(".spec.")
    }

    private static func javaScript(_ lines: [String], fileName: String) -> [EntryPoint] {
        let lower = fileName.lowercased()
        guard !lower.hasSuffix(".d.ts") else { return [] }
        if isJavaScriptTest(fileName) || lines.contains(where: { $0.contains("'node:test'") || $0.contains("\"node:test\"") }) {
            // The file as a whole from its first line, then each test by its name.
            var found = [EntryPoint(line: 1, kind: .main, name: "main", language: .javascript)]
            for (index, line) in lines.enumerated() {
                if let match = line.firstMatch(of: /^\s*(?:test|it)(?:\.only)?\s*\(\s*(['"`])(.+?)\1/) {
                    found.append(EntryPoint(line: index + 1, kind: .test, name: String(match.2), language: .javascript))
                }
            }
            return found
        }
        guard let first = lines.firstIndex(where: { line in
            let t = line.trimmingCharacters(in: .whitespaces)
            return !t.isEmpty && !t.hasPrefix("//") && !t.hasPrefix("/*") && !t.hasPrefix("*") && !t.hasPrefix("#!") && !t.hasPrefix("import ") && !t.hasPrefix("\"use ")
        }) else { return [] }
        return [EntryPoint(line: first + 1, kind: .main, name: "main", language: .javascript)]
    }

    /// A C# program's `Main`, or `Program.cs`'s top-level statements; and its tests — xUnit's `[Fact]` and
    /// `[Theory]`, NUnit's `[Test]` and `[TestCase]`, MSTest's `[TestMethod]` — named `Class.Method`.
    private static func csharp(_ lines: [String], fileName: String) -> [EntryPoint] {
        var found: [EntryPoint] = []
        var className: String?
        var marked = false
        for (index, line) in lines.enumerated() {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if let match = trimmed.firstMatch(of: /^(?:(?:public|internal|private|sealed|static|abstract|partial)\s+)*class\s+(\w+)/) {
                className = String(match.1)
            }
            if trimmed.firstMatch(of: /\bstatic\s+(?:async\s+)?(?:void|int|Task(?:<int>)?)\s+Main\s*\(/) != nil {
                found.append(EntryPoint(line: index + 1, kind: .main, name: "Main", language: .csharp))
            } else if trimmed.firstMatch(of: /^\[(?:Fact|Theory|Test|TestCase|TestMethod)\b/) != nil {
                marked = true
                continue
            } else if marked, let match = trimmed.firstMatch(of: /^(?:\[.*\]\s*)*(?:(?:public|private|internal|protected|async|static|virtual)\s+)+(?:[\w<>\[\],?]+)\s+(\w+)\s*\(/) {
                found.append(EntryPoint(line: index + 1, kind: .test, name: (className.map { $0 + "." } ?? "") + String(match.1), language: .csharp))
            }
            if !trimmed.isEmpty && !trimmed.hasPrefix("[") { marked = false }
        }
        // Top-level statements: Program.cs whose first code isn't a namespace, a type or a using.
        if fileName == "Program.cs", !found.contains(where: { $0.kind == .main }),
           let first = lines.firstIndex(where: { line in
               let t = line.trimmingCharacters(in: .whitespaces)
               return !t.isEmpty && !t.hasPrefix("//") && !t.hasPrefix("using ") && !t.hasPrefix("#")
           }),
           lines[first].trimmingCharacters(in: .whitespaces).firstMatch(of: /^(?:namespace|(?:public\s+|internal\s+)?(?:static\s+)?(?:class|record|struct|interface|enum))\b/) == nil {
            found.insert(EntryPoint(line: first + 1, kind: .main, name: "Main", language: .csharp), at: 0)
        }
        return found
    }

    /// A Java class's `main` — `static void main(String[] args)`, or the instance `void main()` of Java 21 and later — named by the class
    /// with its package, as Java starts it; and JUnit's `@Test` methods, named `Class#method`.
    private static func java(_ lines: [String], fileName: String) -> [EntryPoint] {
        var found: [EntryPoint] = []
        var package: String?
        var className: String?
        var marked = false
        let fileClass = (fileName as NSString).deletingPathExtension
        func qualified(_ name: String) -> String { package.map { "\($0).\(name)" } ?? name }
        for (index, line) in lines.enumerated() {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if let match = trimmed.firstMatch(of: /^package\s+([\w.]+)\s*;/) { package = String(match.1) }
            if className == nil, let match = trimmed.firstMatch(of: /^(?:(?:public|final|abstract)\s+)*(?:class|record|enum|interface)\s+(\w+)/) {
                className = String(match.1)
            }
            if trimmed.firstMatch(of: /^(?:(?:public|protected|static|final)\s+)*void\s+main\s*\(\s*(?:(?:final\s+)?String\s*(?:\[\s*\]|\.\.\.)\s*\w+)?\s*\)/) != nil {
                found.append(EntryPoint(line: index + 1, kind: .main, name: qualified(className ?? fileClass), language: .java))
            } else if trimmed.firstMatch(of: /^@(?:Test|ParameterizedTest|RepeatedTest)\b/) != nil {
                marked = true
                continue
            } else if marked, let match = trimmed.firstMatch(of: /^(?:@\w+(?:\(.*\))?\s*)*(?:(?:public|protected|private|static|final)\s+)*void\s+(\w+)\s*\(/) {
                found.append(EntryPoint(line: index + 1, kind: .test, name: "\(className ?? fileClass)#\(match.1)", language: .java))
            }
            if !trimmed.isEmpty && !trimmed.hasPrefix("@") { marked = false }
        }
        return found
    }

    /// Kotlin's top-level `fun main`, named as the JVM starts it: the file's class — `MainKt` for `main.kt`, or its
    /// `@file:JvmName` — with its package; and JUnit's or kotlin.test's `@Test` functions, `Class#name`, a backticked
    /// name as it is.
    private static func kotlin(_ lines: [String], fileName: String) -> [EntryPoint] {
        var found: [EntryPoint] = []
        var package: String?
        var className: String?
        var marked = false
        let base = (fileName as NSString).deletingPathExtension
        var fileClass = base.prefix(1).uppercased() + base.dropFirst() + "Kt"
        func qualified(_ name: String) -> String { package.map { "\($0).\(name)" } ?? name }
        for (index, line) in lines.enumerated() {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if let match = trimmed.firstMatch(of: /^package\s+([\w.]+)/) { package = String(match.1) }
            if let match = trimmed.firstMatch(of: /^@file:JvmName\(\s*"(\w+)"\s*\)/) { fileClass = String(match.1) }
            if className == nil, let match = trimmed.firstMatch(of: /^(?:(?:public|internal|open|abstract|data|sealed|final|private)\s+)*(?:class|object)\s+(\w+)/) {
                className = String(match.1)
            }
            if line.firstMatch(of: /^(?:(?:public|internal)\s+)?(?:suspend\s+)?fun\s+main\s*\(/) != nil {
                found.append(EntryPoint(line: index + 1, kind: .main, name: qualified(fileClass), language: .kotlin))
                continue
            }
            var rest = Substring(trimmed)
            if let match = rest.firstMatch(of: /^@(?:Test|ParameterizedTest|RepeatedTest)\b(?:\([^)]*\))?\s*/) {
                marked = true
                rest = rest[match.range.upperBound...]
            }
            if marked, let match = rest.firstMatch(of: /^(?:@\w+(?:\([^)]*\))?\s*)*(?:(?:public|internal|open|override|suspend)\s+)*fun\s+(?:`([^`]+)`|(\w+))\s*\(/) {
                let name = match.1.map(String.init) ?? match.2.map(String.init) ?? ""
                found.append(EntryPoint(line: index + 1, kind: .test, name: "\(className ?? fileClass)#\(name)", language: .kotlin))
                marked = false
                continue
            }
            if !rest.isEmpty && !rest.hasPrefix("@") { marked = false }
        }
        return found
    }

    private static func c(_ lines: [String]) -> [EntryPoint] {
        lines.enumerated().compactMap { index, line in
            line.firstMatch(of: /^(?:int|void)\s+main\s*\(/) != nil
                ? EntryPoint(line: index + 1, kind: .main, name: "main", language: .c) : nil
        }
    }

    /// A Dart or Flutter file's `main`, and in a `_test.dart` file its `test`, `testWidgets` and `group` calls by
    /// their descriptions. A test file's `main` runs the whole file.
    private static func dart(_ lines: [String], isTestFile: Bool) -> [EntryPoint] {
        var found: [EntryPoint] = []
        for (index, line) in lines.enumerated() {
            if line.firstMatch(of: /^(?:(?:Future\s*<\s*void\s*>|void|Future|int)\s+)?main\s*\(/) != nil {
                found.append(EntryPoint(line: index + 1, kind: .main, name: "main", language: .dart))
            } else if isTestFile, let match = line.firstMatch(of: /^\s*(?:test|testWidgets|group|testGoldens|blocTest)\s*(?:<[^>]*>)?\(\s*r?(['"])(.+?)\1/) {
                found.append(EntryPoint(line: index + 1, kind: .test, name: String(match.2), language: .dart))
            }
        }
        return found
    }

    /// A Makefile's own targets on their lines, as the run list finds them.
    private static func make(_ lines: [String]) -> [EntryPoint] {
        Makefile.targetLines(lines).map { EntryPoint(line: $0.line, kind: .target, name: $0.name, language: .make) }
    }
}

extension EntryPoint {
    /// Runs it from `folder`, the file's folder on the host; `file` is the file's name there.
    public func runConfiguration(folder: String, file: String) -> RunConfiguration? {
        let command: String? = switch (language, kind) {
        case (.go, .main): Self.fromGoModuleRoot("go run \"$pkg\"")
        case (.go, .test): "go test -run \(RunConfiguration.quote("^\(name)$")) -v ."
        case (.go, .benchmark): "go test -run '^$' -bench \(RunConfiguration.quote("^\(name)$")) -benchmem ."
        case (.python, .main): Self.python(RunConfiguration.quote(file))
        case (.python, _): Self.python("-m pytest " + RunConfiguration.quote("\(file)::\(name)") + " -q")
        case (.rust, .main): "cargo run\(Self.cargoTarget(folder: folder, file: file))"
        case (.rust, _): "cargo test\(Self.cargoTestTarget(folder: folder, file: file)) \(RunConfiguration.quote(name)) -- --nocapture"
        case (.c, _): Self.compile(file, flags: "-g -O0")
        case (.make, _): Self.make(file: file, target: name)
        case (.java, .main): Self.fromJavaProject(maven: "mvn -q compile exec:java -Dexec.mainClass=\(RunConfiguration.quote(name))", gradle: "$gradle -q run",
                                                  plain: "java \(RunConfiguration.quote(file))")
        case (.kotlin, .main): Self.fromJavaProject(maven: "mvn -q compile exec:java -Dexec.mainClass=\(RunConfiguration.quote(name))", gradle: "$gradle -q run",
                                                    plain: Self.kotlinScript(file), java: JavaRuntime.longTermFinder)
        case (.java, _), (.kotlin, _): Self.fromJavaProject(maven: "mvn -q test -Dtest=\(RunConfiguration.quote(name)) -Dsurefire.failIfNoSpecifiedTests=false",
                                              gradle: "$gradle test --tests \(RunConfiguration.quote(name.replacingOccurrences(of: "#", with: ".")))",
                                              plain: "echo 'JUnit tests run in a Maven or Gradle project.' >&2; exit 1",
                                              java: language == .kotlin ? JavaRuntime.longTermFinder : JavaRuntime.finder)
        case (.csharp, .main): Self.fromDotnetProject("dotnet run --project \"$proj\"")
        case (.csharp, _): Self.fromDotnetProject("dotnet test \"$proj\" --filter \(RunConfiguration.quote("FullyQualifiedName~\(name)"))")
        // Node runs TypeScript itself from 22.18; tests go to the project's runner.
        case (.javascript, _) where EntryPoints.isJavaScriptTest(file) || kind == .test: Self.javaScriptTest(file, name: kind == .test ? name : nil)
        case (.javascript, _): "node \(RunConfiguration.quote(file))"
        case (.swift, .main): Self.fromSwiftPackage(file, package: "swift run \"$target\"", script: "swift \(RunConfiguration.quote(file))")
        case (.swift, _): Self.fromSwiftPackage(file, package: "swift test --filter \(RunConfiguration.quote(name))", script: "echo 'Swift tests run in a package with Package.swift.' >&2; exit 1")
        case (.dart, .main) where Self.isDartTest(file):
            Self.fromDartPackage(file, flutter: "flutter test $testDevice \"$rel\"", dart: "dart test \"$rel\"")
        case (.dart, .main):
            Self.fromDartPackage(file, flutter: "flutter run $device -t \"$rel\"", dart: "dart run \"$rel\"")
        case (.dart, _):
            Self.fromDartPackage(file, flutter: "flutter test $testDevice \"$rel\" --plain-name \(RunConfiguration.quote(name))", dart: "dart test \"$rel\" --plain-name \(RunConfiguration.quote(name))")
        case (.shell, _): Self.shellScript(file)
        default: nil
        }
        return command.map { RunConfiguration(name: title, source: source, place: "", steps: [.init(command: $0, folder: folder)]) }
    }

    /// A Go program's commands run from its module root — the folder of the nearest go.mod — as the package
    /// `$pkg`, so config and data found by relative paths behave as when it is run from the project's root.
    static func fromGoModuleRoot(_ command: String) -> String {
        "pkg=$(go list -f '{{.ImportPath}}' .) && root=$(dirname \"$(go env GOMOD)\") && cd \"$root\" && " + command
    }

    /// A Dart file's commands run from its package root — the folder of the nearest pubspec.yaml — with the file
    /// as `$rel` from there: Flutter's when the package depends on the Flutter SDK, Dart's otherwise. A Flutter
    /// app runs on this computer's desktop (`$device`: `-d macos`, `-d linux`) where the app has that platform,
    /// else in Chrome for a web-only app, else on Flutter's own choice; integration tests need it too
    /// (`$testDevice`).
    static func fromDartPackage(_ file: String, flutter: String, dart: String) -> String {
        [
            "here=$(pwd)", "root=$here",
            "while [ \"$root\" != / ] && [ ! -f \"$root/pubspec.yaml\" ]; do root=$(dirname \"$root\"); done",
            "if [ ! -f \"$root/pubspec.yaml\" ]; then root=$here; fi",
            "if [ \"$here\" = \"$root\" ]; then rel=\(RunConfiguration.quote(file)); else rel=\"${here#\"$root\"/}\"/\(RunConfiguration.quote(file)); fi",
            "cd \"$root\"",
            // The device the user chose, else this computer's desktop where the app has it.
            "device=; if [ -n \"${STUDIO_FLUTTER_DEVICE:-}\" ]; then device=\"-d $STUDIO_FLUTTER_DEVICE\"; else case \"$(uname)\" in Darwin) [ -d macos ] && device='-d macos';; Linux) [ -d linux ] && device='-d linux';; esac; fi",
            "if [ -z \"$device\" ] && [ -d web ] && [ ! -d android ] && [ ! -d ios ]; then device='-d chrome'; fi",
            // The bridged browsers are the debugger's.
            "case \"$device\" in *ai-studio-*) echo 'Chrome on this Mac and the bridged Chromium work through the debugger: use Debug.' >&2; exit 2;; esac",
            "testDevice=; case \"$rel\" in integration_test/*) testDevice=$device;; esac",
            "if grep -qE '^[[:space:]]+sdk:[[:space:]]*flutter' pubspec.yaml 2>/dev/null; then \(flutter); else \(dart); fi",
        ].joined(separator: "; ")
    }

    /// A test file's runner from its package's root: Vitest or Jest when installed, Node's own otherwise.
    static func javaScriptTest(_ file: String, name: String?) -> String {
        let filter = name.map { " -t \(RunConfiguration.quote($0))" } ?? ""
        let pattern = name.map { " --test-name-pattern=\(RunConfiguration.quote($0))" } ?? ""
        return [
            "here=$(pwd); root=$here",
            "while [ \"$root\" != / ] && [ ! -f \"$root/package.json\" ]; do root=$(dirname \"$root\"); done",
            "[ -f \"$root/package.json\" ] || root=$here",
            "test_file=\"$here\"/\(RunConfiguration.quote(file)); cd \"$root\"",
            "if [ -f node_modules/vitest/vitest.mjs ]; then npx vitest run \"$test_file\"\(filter)",
            "elif [ -f node_modules/jest/bin/jest.js ]; then npx jest --runInBand \"$test_file\"\(filter)",
            "else node --test\(pattern) \"$test_file\"; fi",
        ].joined(separator: "; ")
    }

    /// A C# file's commands with `$proj`, the nearest `.csproj` above it.
    /// A Java file's commands: from the nearest Maven or Gradle project above (Gradle's wrapper when it has one,
    /// as `$gradle`); a lone file through Java's source launcher.
    package static func fromJavaProject(maven: String, gradle: String, plain: String, java: String = JavaRuntime.finder) -> String {
        [
            java,
            "root=$(pwd)",
            "while [ \"$root\" != / ] && [ ! -f \"$root/pom.xml\" ] && [ ! -f \"$root/build.gradle\" ] && [ ! -f \"$root/build.gradle.kts\" ]; do root=$(dirname \"$root\"); done",
            "if [ -f \"$root/pom.xml\" ]; then cd \"$root\" && \(maven)",
            "elif [ -f \"$root/build.gradle\" ] || [ -f \"$root/build.gradle.kts\" ]; then cd \"$root\"; gradle=gradle; [ -x ./gradlew ] && gradle=./gradlew; \(gradle)",
            "else \(plain); fi",
        ].joined(separator: "\n")
    }

    /// A lone Kotlin file, compiled with `kotlinc` into a jar with Kotlin's runtime and run.
    static func kotlinScript(_ file: String) -> String {
        let jar = "/tmp/ai-studio-kotlin/" + (file as NSString).deletingPathExtension.replacingOccurrences(of: "/", with: "_") + ".jar"
        return "command -v kotlinc >/dev/null || { echo 'A Kotlin file outside a Gradle or Maven project runs with kotlinc, which isn’t on this host.' >&2; exit 127; }; "
            + "mkdir -p /tmp/ai-studio-kotlin && kotlinc \(RunConfiguration.quote(file)) -include-runtime -d \(RunConfiguration.quote(jar)) && java -jar \(RunConfiguration.quote(jar))"
    }


    package static func fromDotnetProject(_ command: String) -> String {
        [
            "d=$(pwd); proj=",
            "while [ \"$d\" != / ]; do proj=$(ls \"$d\"/*.csproj 2>/dev/null | head -1); [ -n \"$proj\" ] && break; d=$(dirname \"$d\"); done",
            "[ -n \"$proj\" ] || { echo 'No .csproj above this file.' >&2; exit 1; }",
            // A project built for a .NET that isn't installed runs on the next major one instead of failing.
            "export DOTNET_ROLL_FORWARD=\"${DOTNET_ROLL_FORWARD:-Major}\"",
            command,
        ].joined(separator: "; ")
    }

    /// A Swift file's commands: in a SwiftPM package — the nearest Package.swift above — from its root, with
    /// `$target` the target the file is in (`Sources/<target>/…`); a lone file as a script.
    package static func fromSwiftPackage(_ file: String, package: String, script: String) -> String {
        [
            "here=$(pwd); root=$here",
            "while [ \"$root\" != / ] && [ ! -f \"$root/Package.swift\" ]; do root=$(dirname \"$root\"); done",
            "if [ -f \"$root/Package.swift\" ]; then rel=\"${here#\"$root\"/}\"; target=$(printf %s \"$rel\" | cut -d/ -f2); cd \"$root\"; \(package); else \(script); fi",
        ].joined(separator: "; ")
    }

    /// A file `flutter test` and `dart test` run: `*_test.dart`.
    static func isDartTest(_ file: String) -> Bool {
        file.hasSuffix("_test.dart")
    }

    /// A shell script, given from its folder, run from its repository's root — as `bash scripts/build.sh` is
    /// typed there — or from its folder outside one: as a program when it is executable, its shebang choosing the
    /// shell; otherwise by the shell its first line names, `bash` when it names none.
    package static func shellScript(_ file: String) -> String {
        [
            "script=\"$(pwd)/\"\(RunConfiguration.quote(file))",
            "root=$(git rev-parse --show-toplevel 2>/dev/null) && cd \"$root\"",
            "if [ -x \"$script\" ]; then \"$script\"; else shell=$(head -n 1 \"$script\" | sed -n 's/^#![[:space:]]*//p'); ${shell:-bash} \"$script\"; fi",
        ].joined(separator: "; ")
    }

    /// The Python of the project's virtual environment — the nearest `.venv` or `venv` above the file — else
    /// `python3`, with `arguments`.
    static func python(_ arguments: String) -> String {
        "py=python3; d=$(pwd); while [ \"$d\" != / ]; do for v in .venv venv; do if [ -x \"$d/$v/bin/python\" ]; then py=\"$d/$v/bin/python\"; break 2; fi; done; d=$(dirname \"$d\"); done; \"$py\" " + arguments
    }

    /// The make program over one file — `-f`, so a `GNUmakefile` next to a `Makefile` or an included `*.mk`
    /// is not mixed up with it — and one of its targets.
    static func make(file: String, target: String) -> String {
        "make -f \(RunConfiguration.quote(file)) \(RunConfiguration.isPlain(target) ? target : RunConfiguration.quote(target))"
    }

    /// Cargo's flag for the binary a file is: `src/bin/x.rs` or `src/bin/x/main.rs` is `--bin x`,
    /// `examples/x.rs` is `--example x`; the package's own binary needs none.
    package static func cargoTarget(folder: String, file: String) -> String {
        let stem = (file as NSString).deletingPathExtension
        let parent = (folder as NSString).lastPathComponent
        let grandparent = ((folder as NSString).deletingLastPathComponent as NSString).lastPathComponent
        if parent == "bin" && grandparent == "src" { return " --bin \(RunConfiguration.quote(stem))" }
        if file == "main.rs" && grandparent == "bin" { return " --bin \(RunConfiguration.quote(parent))" }
        if parent == "examples" { return " --example \(RunConfiguration.quote(stem))" }
        return ""
    }

    /// Cargo's flag for the test target a file is: an integration test in `tests/x.rs` is `--test x`, others
    /// are in the targets above. Tests are matched by name: `--exact` would need the module path —
    /// `tests::adds` for `adds` in `mod tests` — and without it ran nothing.
    package static func cargoTestTarget(folder: String, file: String) -> String {
        if (folder as NSString).lastPathComponent == "tests" {
            return " --test \(RunConfiguration.quote((file as NSString).deletingPathExtension))"
        }
        return cargoTarget(folder: folder, file: file)
    }

    /// Compiles a C-family file with its own compiler — C++ and Objective-C don't link under plain `cc` — and
    /// runs it.
    static func compile(_ file: String, flags: String) -> String {
        let compiler = switch (file as NSString).pathExtension.lowercased() {
        case "cc", "cpp", "cxx": "c++"
        case "mm": "c++ -fobjc-arc -framework Foundation"
        case "m": "cc -fobjc-arc -framework Foundation"
        default: "cc"
        }
        return "\(compiler) \(flags) \(RunConfiguration.quote(file)) -o \"${TMPDIR:-/tmp}/ais-main\" && \"${TMPDIR:-/tmp}/ais-main\""
    }

    /// Built for speed rather than debugging, and run; nil where a build has no such difference.
    public func releaseConfiguration(folder: String, file: String) -> RunConfiguration? {
        let command: String? = switch (language, kind) {
        case (.go, .main):
            Self.fromGoModuleRoot("go build -trimpath -ldflags '-s -w' -o \"${TMPDIR:-/tmp}/ais-release\" \"$pkg\" && \"${TMPDIR:-/tmp}/ais-release\"")
        case (.rust, .main): "cargo run --release\(Self.cargoTarget(folder: folder, file: file))"
        case (.c, .main): Self.compile(file, flags: "-O2")
        case (.dart, .main) where !Self.isDartTest(file):
            Self.fromDartPackage(file, flutter: "flutter run --release $device -t \"$rel\"",
                                 dart: "dart compile exe \"$rel\" -o \"${TMPDIR:-/tmp}/ais-dart\" && \"${TMPDIR:-/tmp}/ais-dart\"")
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
            Self.python("-m cProfile -s cumulative \(RunConfiguration.quote(file)) | head -80")
        case (.dart, .main) where !Self.isDartTest(file):
            // Flutter's profile mode, and for Dart the VM service whose DevTools page has the CPU profiler.
            Self.fromDartPackage(file, flutter: "flutter run --profile $device -t \"$rel\"", dart: "dart run --observe \"$rel\"")
        default:
            nil
        }
        return command.map { RunConfiguration(name: "Profile " + title, source: source, place: "", steps: [.init(command: $0, folder: folder)]) }
    }

    public var title: String {
        switch kind {
        case .main where language == .shell: name
        case .main: language == .python ? "__main__" : "main"
        case .test, .benchmark: name
        case .target: "make \(name)"
        }
    }

    /// How the bar over the file names it, as its language writes it.
    public var signature: String {
        switch (language, kind) {
        case (.go, .main): "func main()"
        case (.rust, .main): "fn main()"
        case (.c, .main), (.dart, .main), (.java, .main): "main()"
        case (.kotlin, .main): "fun main()"
        case (.python, .main): "if __name__ == \"__main__\""
        default: title
        }
    }

    private var source: RunConfiguration.Source {
        switch language {
        case .go: .go
        case .python: .python
        case .rust: .cargo
        case .c, .make: .make
        case .dart: .flutter
        case .swift: .swift
        case .javascript: .npm
        case .csharp: .dotnet
        case .java: .java
        case .kotlin: .kotlin
        case .shell: .shell
        }
    }
}
