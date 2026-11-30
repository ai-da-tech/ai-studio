import Foundation
import Testing
@testable import Running

/// The commands of entry points other than Go's, run with the real tools of this Mac: a Makefile target, C,
/// C++ and Objective-C mains, and a Python main inside a virtual environment.
@Suite struct EntryToolchainTests {
    private func folder() throws -> URL {
        let folder = FileManager.default.temporaryDirectory.appending(path: "entry-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder
    }

    private func shell(_ command: String, in folder: URL) throws -> (status: Int32, output: String) {
        let process = Process()
        process.executableURL = URL(filePath: "/bin/zsh")
        // Homebrew's rustup keeps cargo in its keg, as the app's own PATH has it.
        process.arguments = ["-l", "-c", "export PATH=/opt/homebrew/opt/rustup/bin:$HOME/.cargo/bin:$PATH; " + command]
        process.currentDirectoryURL = folder
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        try process.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return (process.terminationStatus, String(decoding: data, as: UTF8.self))
    }

    /// Runs the file's first entry point as the Run button does.
    private func run(_ name: String, _ text: String, in folder: URL, release: Bool = false) throws -> (status: Int32, output: String) {
        try Data(text.utf8).write(to: folder.appending(path: name))
        let entry = try #require(EntryPoints.find(fileName: name, text: text).first)
        let configuration = release
            ? entry.releaseConfiguration(folder: folder.path, file: name)
            : entry.runConfiguration(folder: folder.path, file: name)
        return try shell(try #require(configuration).script, in: folder)
    }

    @Test(.enabled(if: FileManager.default.isExecutableFile(atPath: "/usr/bin/make")))
    func makefileTarget() throws {
        let folder = try folder()
        defer { try? FileManager.default.removeItem(at: folder) }
        // A GNUmakefile next to it would win under plain `make`: the target runs from its own file.
        try Data("hello:\n\t@echo wrong file\n".utf8).write(to: folder.appending(path: "GNUmakefile"))
        let text = "GREETING := from make\n.PHONY: hello\nhello: deps\n\t@echo $(GREETING)\ndeps:\n\t@echo deps first\n"
        let ran = try run("Makefile", text, in: folder)
        #expect(ran.status == 0, "\(ran.output)")
        #expect(ran.output.contains("deps first") && ran.output.contains("from make") && !ran.output.contains("wrong file"), "\(ran.output)")
    }

    @Test(.enabled(if: FileManager.default.isExecutableFile(atPath: "/usr/bin/c++")))
    func cFamilyMains() throws {
        let folder = try folder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let c = try run("a.c", "#include <stdio.h>\nint main(void) { printf(\"from c\\n\"); return 0; }\n", in: folder)
        #expect(c.status == 0 && c.output.contains("from c"), "\(c.output)")
        let cpp = "#include <iostream>\n#include <string>\nint main() { std::string s = \"from c++\"; std::cout << s << std::endl; }\n"
        let ranCpp = try run("a.cpp", cpp, in: folder)
        #expect(ranCpp.status == 0 && ranCpp.output.contains("from c++"), "\(ranCpp.output)")
        let released = try run("b.cc", cpp, in: folder, release: true)
        #expect(released.status == 0 && released.output.contains("from c++"), "\(released.output)")
        let objc = "#import <Foundation/Foundation.h>\nint main(void) { @autoreleasepool { NSLog(@\"%@\", @\"from objc\"); } return 0; }\n"
        let ranObjC = try run("a.m", objc, in: folder)
        #expect(ranObjC.status == 0 && ranObjC.output.contains("from objc"), "\(ranObjC.output)")
    }

    @Test(.enabled(if: FileManager.default.isExecutableFile(atPath: "/usr/bin/python3")))
    func pythonMainUsesTheProjectsVirtualEnvironment() throws {
        let root = try folder()
        defer { try? FileManager.default.removeItem(at: root) }
        let made = try shell("python3 -m venv .venv", in: root)
        try #require(made.status == 0, "\(made.output)")
        let package = root.appending(path: "app/cli")
        try FileManager.default.createDirectory(at: package, withIntermediateDirectories: true)
        let ran = try run("main.py", "import sys\n\nif __name__ == \"__main__\":\n    print(sys.prefix)\n", in: package)
        #expect(ran.status == 0, "\(ran.output)")
        #expect(ran.output.contains(".venv"), "\(ran.output)")
    }

    static let hasCargo = ["/opt/homebrew/opt/rustup/bin/cargo", NSHomeDirectory() + "/.cargo/bin/cargo"].contains { FileManager.default.isExecutableFile(atPath: $0) }

    /// A binary, an example, a unit test in `mod tests` and an integration test, each run by its own file.
    @Test(.enabled(if: hasCargo), .timeLimit(.minutes(5)))
    func rustTargets() throws {
        let root = try folder()
        defer { try? FileManager.default.removeItem(at: root) }
        for path in ["src/bin", "examples", "tests"] {
            try FileManager.default.createDirectory(at: root.appending(path: path), withIntermediateDirectories: true)
        }
        try Data("[package]\nname = \"demo\"\nversion = \"0.1.0\"\nedition = \"2021\"\n".utf8).write(to: root.appending(path: "Cargo.toml"))
        let lib = "pub fn add(a: i32, b: i32) -> i32 { a + b }\n\n#[cfg(test)]\nmod tests {\n    #[test]\n    fn adds() { assert_eq!(super::add(1, 2), 3); }\n}\n"
        let src = root.appending(path: "src")
        let unit = try run("lib.rs", lib, in: src)
        #expect(unit.status == 0 && unit.output.contains("tests::adds ... ok"), "\(unit.output)")
        let main = try run("main.rs", "fn main() { println!(\"from the package\"); }\n", in: src)
        #expect(main.status == 0 && main.output.contains("from the package"), "\(main.output)")
        let bin = try run("tool.rs", "fn main() { println!(\"from the tool\"); }\n", in: src.appending(path: "bin"))
        #expect(bin.status == 0 && bin.output.contains("from the tool"), "\(bin.output)")
        let example = try run("demo.rs", "fn main() { println!(\"from the example\"); }\n", in: root.appending(path: "examples"), release: true)
        #expect(example.status == 0 && example.output.contains("from the example"), "\(example.output)")
        let integration = try run("api.rs", "#[test]\nfn works() { assert_eq!(demo::add(2, 2), 4); }\n", in: root.appending(path: "tests"))
        #expect(integration.status == 0 && integration.output.contains("works ... ok"), "\(integration.output)")
    }

    static let hasFlutter = FileManager.default.isExecutableFile(atPath: "/opt/homebrew/bin/flutter")

    /// A Dart program in `bin/` runs and builds from its package root, which it reads a file from.
    @Test(.enabled(if: hasFlutter), .timeLimit(.minutes(5)))
    func dartProgram() throws {
        let root = try folder()
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root.appending(path: "bin"), withIntermediateDirectories: true)
        try Data("name: demo\nenvironment:\n  sdk: ^3.0.0\n".utf8).write(to: root.appending(path: "pubspec.yaml"))
        try Data("from the package root\n".utf8).write(to: root.appending(path: "config.txt"))
        let text = "import 'dart:io';\n\nvoid main() {\n  stdout.write(File('config.txt').readAsStringSync());\n}\n"
        let ran = try run("main.dart", text, in: root.appending(path: "bin"))
        #expect(ran.status == 0 && ran.output.contains("from the package root"), "\(ran.output)")
        let released = try run("main.dart", text, in: root.appending(path: "bin"), release: true)
        #expect(released.status == 0 && released.output.contains("from the package root"), "\(released.output)")
    }

    /// A Flutter package's test by its description, and its whole file through its main.
    @Test(.enabled(if: hasFlutter), .timeLimit(.minutes(5)))
    func flutterTests() throws {
        let root = try folder()
        defer { try? FileManager.default.removeItem(at: root) }
        let tests = root.appending(path: "test")
        try FileManager.default.createDirectory(at: tests, withIntermediateDirectories: true)
        try Data("name: demo\nenvironment:\n  sdk: ^3.0.0\ndependencies:\n  flutter:\n    sdk: flutter\ndev_dependencies:\n  flutter_test:\n    sdk: flutter\n".utf8)
            .write(to: root.appending(path: "pubspec.yaml"))
        let text = """
            import 'package:flutter/material.dart';
            import 'package:flutter_test/flutter_test.dart';

            void main() {
              group('counter', () {
                test('adds one', () => expect(1 + 1, 2));
                test('fails on purpose', () => expect(1, 2));
              });
              testWidgets('shows a label', (tester) async {
                await tester.pumpWidget(const Directionality(textDirection: TextDirection.ltr, child: Text('hi')));
                expect(find.text('hi'), findsOneWidget);
              });
            }

            """
        try Data(text.utf8).write(to: tests.appending(path: "counter_test.dart"))
        let found = EntryPoints.find(fileName: "counter_test.dart", text: text)
        #expect(found.map(\.name) == ["main", "counter", "adds one", "fails on purpose", "shows a label"])
        for (name, passes) in [("adds one", true), ("shows a label", true), ("fails on purpose", false)] {
            let entry = try #require(found.first { $0.name == name })
            let ran = try shell(try #require(entry.runConfiguration(folder: tests.path, file: "counter_test.dart")).script, in: tests)
            #expect((ran.status == 0) == passes, "\(name): \(ran.output)")
            #expect(ran.output.contains(name), "\(name): \(ran.output)")
        }
        let whole = try shell(try #require(found[0].runConfiguration(folder: tests.path, file: "counter_test.dart")).script, in: tests)
        #expect(whole.status != 0 && whole.output.contains("+2 -1"), "the whole file: \(whole.output)")
    }
}
