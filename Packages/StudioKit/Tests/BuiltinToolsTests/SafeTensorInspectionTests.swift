import Foundation
import Testing
@testable import BuiltinTools

struct SafeTensorInspectionTests {
    private func inspect(_ header: String, bytes: Int = 4) async throws -> ArtifactInspection {
        let url = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString + ".safetensors")
        defer { try? FileManager.default.removeItem(at: url) }
        var data = withUnsafeBytes(of: UInt64(header.utf8.count).littleEndian) { Data($0) }
        data.append(contentsOf: header.utf8)
        data.append(Data(count: bytes))
        try data.write(to: url)
        return try await ArtifactInspection.inspect(url)
    }

    @Test func scalarAndEmptyTensor() async throws {
        let header = """
        {"__metadata__":{"origin":"test"},"z":{"dtype":"F32","shape":[],"data_offsets":[0,4]},
         "a":{"dtype":"U8","shape":[0,2],"data_offsets":[0,0]}}
        """
        let report = try await inspect(header)
        #expect(!report.incomplete)
        #expect(report.groups.last?.rows.count == 2)
        #expect(report.groups.last?.rows.last?.hasSuffix("offset=\(8 + header.utf8.count) bytes=4") == true)
        let unknown = try await inspect(header.replacingOccurrences(of: "F32", with: "NEW"))
        #expect(unknown.incomplete)
    }

    @Test(arguments: [
        #"{"a":{"dtype":"F32","shape":[2],"data_offsets":[0,4]}}"#,
        #"{"a":{"dtype":"U8","shape":[3],"data_offsets":[1,4]}}"#,
        #"{"a":{"dtype":"U8","shape":[5],"data_offsets":[0,5]}}"#,
        #"{"a":{"dtype":"U8","shape":[4],"data_offsets":[0,4]},"b":{"dtype":"U8","shape":[1],"data_offsets":[3,4]}}"#,
        #"{"a":{"dtype":"F64","shape":[18446744073709551615,2],"data_offsets":[0,4]}}"#
    ])
    func invalidLayout(header: String) async {
        await #expect(throws: CocoaError.self) { try await inspect(header) }
    }

    @Test func indexWithoutLocalShards() async throws {
        let url = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString + ".safetensors.index.json")
        defer { try? FileManager.default.removeItem(at: url) }
        try Data(#"{"weight_map":{"a":"../missing","b":"../missing"}}"#.utf8).write(to: url)
        let report = try await ArtifactInspection.inspect(url)
        #expect(report.groups.first?.rows == ["tensors = 2", "shards = 1"])
        #expect(report.groups.last?.rows.count == 2)
    }
}
