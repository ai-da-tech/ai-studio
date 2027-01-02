import Foundation
import Testing
@testable import BuiltinTools

struct PickleInspectionTests {
    @Test func referencesAndOpaqueBytes() throws {
        var data = Data([0x80, 4, 0x43, 5])
        data.append(contentsOf: "cx\ny\n".utf8)
        data.append(contentsOf: [0x30, 0x8c, 1, 97, 0x94, 0x8c, 1, 98, 0x94, 0x93, 0x2e])
        let report = try PickleInspection.inspect(data)
        #expect(report.groups.last?.rows == ["\"a\".\"b\""])
        #expect(!report.incomplete)
        let unresolved = try PickleInspection.inspect(Data([0x80, 4, 0x68, 0, 0x68, 1, 0x93, 0x2e]))
        #expect(unresolved.incomplete)
    }

    @Test func memoizedStringsAcrossFrames() throws {
        // NONE takes slot zero. Module and class occupy slots one and two.
        var data = Data([0x80, 4, 0x4e, 0x94, 0x30, 0x8c, 1, 97, 0x94, 0x8c, 1, 98, 0x94, 0x93, 0x30])
        data.append(contentsOf: [0x95, 6, 0, 0, 0, 0, 0, 0, 0, 0x68, 1, 0x68, 2, 0x93, 0x2e])
        let report = try PickleInspection.inspect(data)
        #expect(report.groups.last?.rows == ["\"a\".\"b\"", "\"a\".\"b\""])
        #expect(!report.incomplete)
    }

    @Test func explicitMemoSlotsAndOverwrite() throws {
        var data = Data([0x80, 4, 0x8c, 1, 97])
        data.append(contentsOf: "p7\n0".utf8)
        data.append(contentsOf: [0x8c, 1, 98, 0x72, 0, 1, 0, 0, 0x30])
        data.append(contentsOf: "g7\n".utf8)
        data.append(contentsOf: [0x6a, 0, 1, 0, 0, 0x93, 0x30, 0x4e, 0x71, 7, 0x30,
                                 0x68, 7, 0x6a, 0, 1, 0, 0, 0x93, 0x2e])
        let report = try PickleInspection.inspect(data)
        #expect(report.groups.last?.rows == ["\"a\".\"b\""])
        #expect(report.incomplete)
    }

    @Test func memoLimitAndInvalidIndices() throws {
        var data = Data([0x80, 4, 0x4e])
        data.append(Data(repeating: 0x94, count: 65_537))
        data.append(0x2e)
        let report = try PickleInspection.inspect(data)
        #expect(report.incomplete)
        #expect(report.groups.first?.rows.contains("memoLimit = 65536") == true)
        #expect(throws: CocoaError.self) { try PickleInspection.inspect(Data("g-1\n.".utf8)) }
        #expect(throws: CocoaError.self) { try PickleInspection.inspect(Data([0x6a, 0, 0])) }
    }

    @Test func framesAndTruncation() throws {
        var frame = Data([0x80, 5, 0x95, 2, 0, 0, 0, 0, 0, 0, 0, 0x4e, 0x2e])
        let report = try PickleInspection.inspect(frame)
        #expect(!report.incomplete)
        frame[3] = 3
        #expect(throws: CocoaError.self) { try PickleInspection.inspect(frame) }
        #expect(throws: CocoaError.self) { try PickleInspection.inspect(Data([0x43, 4, 0x2e])) }
        #expect(throws: CocoaError.self) { try PickleInspection.inspect(Data("cmod\nname".utf8)) }
    }

    @Test func torchArchive() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: root.appending(path: "model/data"), withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try Data(("ctorch\nTensor\n." + String(repeating: " ", count: 100)).utf8).write(to: root.appending(path: "model/data.pkl"))
        try Data([1]).write(to: root.appending(path: "model/data/0"))
        let result = try await ProcessRunner.run("/usr/bin/zip", ["-q", "test.zip", "model/data.pkl", "model/data/0"], in: root)
        try #require(result.status == 0)
        let url = root.appending(path: "test.pt")
        try FileManager.default.moveItem(at: root.appending(path: "test.zip"), to: url)
        let report = try await ArtifactInspection.inspect(url)
        #expect(report.format == "PyTorch ZIP")
        #expect(report.groups.first?.rows.contains("storageEntries = 1") == true)
        #expect(report.groups.last?.rows == ["\"torch\".\"Tensor\""])
        var data = try Data(contentsOf: url)
        let central = try #require(data.range(of: Data([0x50, 0x4b, 1, 2]))).lowerBound
        data[22] ^= 1
        data[central + 24] ^= 1
        try data.write(to: url)
        await #expect(throws: CocoaError.self) { try await ArtifactInspection.inspect(url) }
    }
}
