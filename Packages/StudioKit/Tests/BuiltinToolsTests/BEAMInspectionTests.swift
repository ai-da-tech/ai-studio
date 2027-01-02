import Foundation
import Testing
@testable import BuiltinTools

struct BEAMInspectionTests {
    private func words(_ values: [UInt32]) -> Data {
        var result = Data()
        for value in values { withUnsafeBytes(of: value.bigEndian) { result.append(contentsOf: $0) } }
        return result
    }

    private func chunk(_ name: String, _ bytes: Data) -> Data {
        Data(name.utf8) + words([UInt32(bytes.count)]) + bytes + Data(repeating: 0, count: (4 - bytes.count % 4) % 4)
    }

    private func module(_ chunks: Data) -> Data {
        Data("FOR1".utf8) + words([UInt32(chunks.count + 4)]) + Data("BEAM".utf8) + chunks
    }

    @Test func tables() async throws {
        var chunks = chunk("AtU8", words([0]))
        chunks += chunk("AtU8", words([2]) + Data([1, 109, 1, 102]))
        chunks += chunk("ImpT", words([1, 1, 2, 0]))
        chunks += chunk("ExpT", words([1, 2, 0, 3]))
        chunks += chunk("FunT", words([1, 2, 0, 3, 1, 0, 7]))
        chunks += chunk("Code", words([16, 0, 10, 4, 1]))
        let file = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString + ".beam")
        defer { try? FileManager.default.removeItem(at: file) }
        try module(chunks).write(to: file)
        let report = try await ArtifactInspection.inspect(file)
        #expect(!report.incomplete)
        #expect(report.groups.first { $0.key == "chunks" }?.rows.count == 6)
        #expect(report.groups.first { $0.key == "ImpT" }?.rows == ["\"m\":\"f\"/0"])
        #expect(report.groups.first { $0.key == "ExpT" }?.rows == ["\"f\"/0 label=3"])
        #expect(report.groups.first { $0.key == "FunT" }?.rows.first?.contains("uniq=7") == true)
        let saved = try JSONDecoder().decode(ArtifactInspection.self, from: JSONEncoder().encode(report))
        #expect(saved.groups.last?.rows.last == "instructionBytes = 0")
        let compressed = try await ProcessRunner.run("/usr/bin/gzip", ["-c"], input: module(chunks), retainData: true)
        let bytes = try #require(compressed.completeData)
        let decoded = try await BEAMInspection.inspect(bytes)
        #expect(decoded.groups.last?.rows == report.groups.last?.rows)
    }

    @Test func limits() async throws {
        let invalid = module(chunk("AtU8", words([5001])))
        let report = try await BEAMInspection.inspect(invalid)
        #expect(report.incomplete)
        let extra = try await BEAMInspection.inspect(module(Data()) + Data([1]))
        #expect(extra.incomplete)
        var padded = chunk("Test", Data([1]))
        padded[padded.count - 1] = 1
        let badPadding = try await BEAMInspection.inspect(module(padded))
        #expect(badPadding.incomplete)
        await #expect(throws: CocoaError.self) { try await BEAMInspection.inspect(Data(invalid.dropLast())) }
    }
}
