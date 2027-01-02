import Foundation
import Testing
@testable import BuiltinTools

struct DenoCompileTests {
    private func inspect(_ ext: String, _ bytes: [UInt8]) async throws -> ArtifactInspection {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + "." + ext)
        defer { try? FileManager.default.removeItem(at: url) }
        try Data(bytes).write(to: url)
        let report = try await ArtifactInspection.inspect(url)
        let response = try await InspectArtifactTool().call(.object(["path": .string(url.path)]))
        let remote = try JSONDecoder().decode(ArtifactInspection.self, from: Data(response.content.utf8))
        #expect(remote.groups.map(\.rows) == report.groups.map(\.rows))
        return report
    }

    private func rows(_ report: ArtifactInspection, _ key: String) -> [String] {
        report.groups.first { $0.key == key }?.rows ?? []
    }

    private let magic = Array("d3n0l4nd".utf8)
    private let metadata = Array(#"{"argv":["--secret"],"entrypointKey":"file:///main.ts","seed":null}"#.utf8)

    private func be(_ value: Int) -> [UInt8] { (0..<8).reversed().map { UInt8(truncatingIfNeeded: value >> ($0 * 8)) } }

    @Test func legacyTrailerListsMetadataKeysOnly() async throws {
        let host = [0x7f, 0x45, 0x4c, 0x46] + [UInt8](repeating: 0, count: 60)
        let eszip = Array("ESZIP2.2".utf8) + [UInt8](repeating: 1, count: 24)
        let bytes = host + eszip + metadata + magic + be(host.count) + be(host.count + eszip.count)
        let report = try await inspect("x86_64", bytes)
        #expect(report.format == "Deno compile")
        #expect(!report.incomplete)
        let header = rows(report, "header")
        #expect(header.contains("layout = legacy trailer (24 bytes)"))
        #expect(header.contains("eszipOffset = 64"))
        #expect(header.contains("eszipBytes = 32"))
        #expect(header.contains("metadataBytes = \(metadata.count)"))
        #expect(rows(report, "metadataKeys") == ["argv", "entrypointKey", "seed"])
        #expect(rows(report, "eszip") == ["ESZIP2.2 offset=64"])
        #expect(!report.groups.flatMap(\.rows).contains { $0.contains("--secret") || $0.contains("main.ts") })
    }

    @Test func embeddedSectionWithLengthPrefixedMetadata() async throws {
        var length = [UInt8](repeating: 0, count: 8)
        length[0] = UInt8(metadata.count)
        let bytes = [UInt8](Data("MZ".utf8)) + [UInt8](repeating: 0, count: 100) + magic + length + metadata + [UInt8](repeating: 0, count: 50)
        let report = try await inspect("exe", bytes)
        #expect(rows(report, "header").contains("layout = embedded section"))
        #expect(rows(report, "header").contains("sectionOffset = 102"))
        #expect(rows(report, "metadataKeys").count == 3)
    }

    @Test func invalidTrailerIsIncompleteAndPlainHostFallsThrough() async throws {
        let bad = [UInt8](repeating: 0, count: 64) + magic + be(1000) + be(2000)
        let report = try await inspect("arm64", bad)
        #expect(rows(report, "header").contains("legacyTrailer = invalid offsets"))
        #expect(report.incomplete)
        #expect(try DenoCompile.inspect(FileHandle(forReadingFrom: URL(filePath: "/bin/ls"))) == nil)
    }
}
