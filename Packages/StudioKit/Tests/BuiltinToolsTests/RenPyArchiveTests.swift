import Foundation
import Testing
@testable import BuiltinTools

struct RenPyArchiveTests {
    private func inspect(_ contents: Data) async throws -> ArtifactInspection {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".rpa")
        defer { try? FileManager.default.removeItem(at: url) }
        try contents.write(to: url)
        let report = try await ArtifactInspection.inspect(url)
        let response = try await InspectArtifactTool().call(.object(["path": .string(url.path)]))
        let remote = try JSONDecoder().decode(ArtifactInspection.self, from: Data(response.content.utf8))
        #expect(remote.groups.map(\.rows) == report.groups.map(\.rows))
        return report
    }

    private func rows(_ report: ArtifactInspection, _ key: String) -> [String] {
        report.groups.first { $0.key == key }?.rows ?? []
    }

    /// Builds an archive the way Ren'Py's archiver does, with the system Python's pickle.
    private func python(_ script: String) throws -> Data {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        process.arguments = ["-I", "-c", script]
        let pipe = Pipe()
        process.standardOutput = pipe
        try process.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        #expect(process.terminationStatus == 0)
        return data
    }

    private func archive(protocol version: Int, version3: Bool = true, index: String? = nil) throws -> Data {
        try python("""
        import pickle, sys, zlib
        key = 0x42424242 if \(version3 ? "True" : "False") else 0
        body = b'label start:\\n' + b'x' * 20
        head_len = 34 if key else 25
        entries = {'script.rpy': [(head_len ^ key, len(body) ^ key, b'')], 'images/bg.png': [((head_len + 2) ^ key, 5 ^ key, b'\\x89P')]}
        index = \(index ?? "pickle.dumps(entries, \(version))")
        offset = head_len + len(body)
        head = ('RPA-3.0 %016x %08x\\n' % (offset, key)) if key else ('RPA-2.0 %016x\\n' % offset)
        assert len(head) == head_len
        sys.stdout.buffer.write(head.encode() + body + zlib.compress(index))
        """)
    }

    @Test(arguments: [2, 5]) func pythonPickledIndex(protocol version: Int) async throws {
        let report = try await inspect(try archive(protocol: version))
        #expect(!report.incomplete)
        #expect(rows(report, "header").first == "version = RPA-3.0")
        #expect(rows(report, "header").contains("files = 2"))
        #expect(Set(rows(report, "files")) == ["\"script.rpy\" offset=34 length=33", "\"images/bg.png\" offset=36 length=5 prefix=2"])
    }

    @Test func version2WithoutKey() async throws {
        let report = try await inspect(try archive(protocol: 2, version3: false))
        #expect(!report.incomplete && rows(report, "header").contains("key = 0x0"))
        #expect(rows(report, "files").contains("\"script.rpy\" offset=25 length=33"))
    }

    @Test func codeInPickleIsRefusedAndRangesChecked() async throws {
        // os.system would be called by a real unpickler; the reader must stop at GLOBAL/REDUCE.
        let hostile = try await inspect(try archive(protocol: 2, index: "b\"cos\\nsystem\\n(S'true'\\ntR.\""))
        #expect(hostile.incomplete && rows(hostile, "header").last == "index = unsupportedPickle")

        let outside = try await inspect(try archive(protocol: 2, index: "pickle.dumps({'a': [(10**9 ^ key, 1 ^ key)]}, 2)"))
        #expect(outside.incomplete && rows(outside, "files") == ["\"a\" offset=1000000000 length=1 outOfFile"])

        let garbage = try await inspect(Data("RPA-3.0 0000000000000024 00000000\n".utf8) + Data(repeating: 7, count: 40))
        #expect(garbage.incomplete && rows(garbage, "header").last == "index = undecodable")
    }
}
