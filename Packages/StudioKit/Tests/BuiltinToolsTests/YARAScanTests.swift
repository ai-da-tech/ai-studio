import Foundation
import Testing
@testable import BuiltinTools

@Suite struct YARAScanTests {
    @Test func reportsRuleMatchesFromTheChosenProgram() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let rules = dir.appendingPathComponent("r.yar"), target = dir.appendingPathComponent("t.bin")
        try Data("rule a { condition: true }".utf8).write(to: rules)
        try Data("x".utf8).write(to: target)
        // A stand-in for yara 4 that prints what yara prints and records the arguments it got.
        let stub = dir.appendingPathComponent("yara")
        try Data("#!/bin/sh\necho \"$@\" > \"\(dir.path)/args\"\necho \"Packed_UPX $4\"\necho \"has_url $4\"\necho 'warning: rule slow'\n".utf8).write(to: stub)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: stub.path)

        let report = try await YARAScan.scan(rules: rules, target: dir, executable: stub.path)
        #expect(report.engine == "yara")
        #expect(report.matches == [.init(rule: "Packed_UPX", file: dir.path), .init(rule: "has_url", file: dir.path)])
        #expect(report.warnings == ["warning: rule slow"])
        #expect(!report.incomplete)
        #expect(try String(contentsOf: dir.appendingPathComponent("args"), encoding: .utf8) == "-w -r \(rules.path) \(dir.path)\n")

        let failed = YARAScan.parse("error: syntax error\n", status: 1, timedOut: false, engine: "yara")
        #expect(failed.incomplete && failed.matches.isEmpty && failed.warnings == ["error: syntax error"])
    }

    /// Runs a real yara 4 or YARA-X `yr` named by STUDIO_YARA; skipped without it.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["STUDIO_YARA"] != nil))
    func scansWithARealProgram() async throws {
        let executable = try #require(ProcessInfo.processInfo.environment["STUDIO_YARA"])
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let rules = dir.appendingPathComponent("r.yar"), bad = dir.appendingPathComponent("bad.yar")
        let target = dir.appendingPathComponent("t")
        try FileManager.default.createDirectory(at: target.appendingPathComponent("sub"), withIntermediateDirectories: true)
        try Data("rule has_url { strings: $a = \"http://\" condition: $a }\nrule never { condition: false }\n".utf8).write(to: rules)
        try Data("rule bad { condition: $x }".utf8).write(to: bad)
        try Data("see http://x".utf8).write(to: target.appendingPathComponent("sub/a.txt"))
        try Data("no".utf8).write(to: target.appendingPathComponent("b.bin"))

        let report = try await YARAScan.scan(rules: rules, target: target, executable: executable)
        #expect(report.matches.map(\.rule) == ["has_url"])
        #expect(report.matches.first?.file.hasSuffix("/sub/a.txt") == true)
        #expect(!report.incomplete)

        let failed = try await YARAScan.scan(rules: bad, target: target, executable: executable)
        #expect(failed.incomplete && failed.matches.isEmpty && !failed.warnings.isEmpty)
    }

    @Test func refusesWithoutAChosenProgram() throws {
        let defaults = try #require(UserDefaults(suiteName: "yara-\(UUID().uuidString)"))
        #expect(throws: ToolFailure.self) { try YARAScan.executable(defaults) }
        defaults.set("/nonexistent/yara", forKey: YARAScan.pathKey)
        #expect(throws: ToolFailure.self) { try YARAScan.executable(defaults) }
    }
}
