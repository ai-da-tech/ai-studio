import Foundation
import Testing
@testable import BuiltinTools

struct GGUFInspectionTests {
    private func fixture(version: UInt32 = 3, type: UInt32 = 2, offset: UInt64 = 0,
                         width: UInt64 = 32, alignment: UInt32 = 64) -> Data {
        var data = Data("GGUF".utf8)
        func word<T: FixedWidthInteger>(_ value: T) {
            withUnsafeBytes(of: value.littleEndian) { data.append(contentsOf: $0) }
        }
        func string(_ value: String) {
            word(UInt64(value.utf8.count))
            data.append(contentsOf: value.utf8)
        }
        word(version)
        word(UInt64(1))
        word(UInt64(3))
        string("general.alignment")
        word(UInt32(4))
        word(alignment)
        string("general.architecture")
        word(UInt32(8))
        string("test")
        string("tokens")
        word(UInt32(9))
        word(UInt32(8))
        word(UInt64(2))
        string("abc")
        string("def")
        string("weight")
        word(UInt32(1))
        word(width)
        word(type)
        word(offset)
        while data.count % 64 != 0 { data.append(0) }
        data.append(Data(count: 18))
        return data
    }

    private func inspect(_ data: Data) async throws -> ArtifactInspection {
        let url = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString + ".gguf")
        defer { try? FileManager.default.removeItem(at: url) }
        try data.write(to: url)
        return try await ArtifactInspection.inspect(url)
    }

    @Test(arguments: [UInt32(2), UInt32(3)])
    func quantized(version: UInt32) async throws {
        let report = try await inspect(fixture(version: version))
        #expect(!report.incomplete)
        #expect(report.groups.first?.rows.contains("alignment = 64") == true)
        #expect(report.groups.last?.rows.first?.hasSuffix("bytes=18") == true)
    }

    @Test func malformedAndUnknown() async throws {
        let unknown = try await inspect(fixture(type: 999))
        #expect(unknown.incomplete)
        for data in [Data(fixture().dropLast()), fixture(offset: 1), fixture(width: 31),
                     fixture(alignment: 3), fixture(type: 0, width: .max)] {
            await #expect(throws: CocoaError.self) { try await inspect(data) }
        }
    }
}
