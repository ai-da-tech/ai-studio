import Foundation
import Testing
@testable import BuiltinTools

struct EVMInspectionTests {
    private func inspect(_ contents: Data) async throws -> ArtifactInspection {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".evm")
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

    /// A Solidity-style dispatcher with two selectors and a CBOR metadata trailer.
    private var contract: [UInt8] {
        let body: [UInt8] = [
            0x60, 0x80, 0x60, 0x40, 0x52,                   // PUSH1 0x80 PUSH1 0x40 MSTORE
            0x60, 0x00, 0x35, 0x60, 0xe0, 0x1c,             // PUSH1 0 CALLDATALOAD PUSH1 0xe0 SHR
            0x80, 0x63, 0xa9, 0x05, 0x9c, 0xbb, 0x14, 0x60, 0x20, 0x57, // DUP1 PUSH4 transfer EQ PUSH1 JUMPI
            0x80, 0x63, 0x70, 0xa0, 0x82, 0x31, 0x14, 0x60, 0x24, 0x57, // DUP1 PUSH4 balanceOf EQ PUSH1 JUMPI
            0x5f, 0x80, 0xfd, 0x5b, 0x00, 0x5b, 0x33, 0xff, // PUSH0 DUP1 REVERT JUMPDEST STOP JUMPDEST CALLER SELFDESTRUCT
            0xfe,                                           // INVALID separator
        ]
        var cbor: [UInt8] = [0xa2, 0x64] + Array("ipfs".utf8) + [0x58, 0x22] + [UInt8](repeating: 0x12, count: 34)
        cbor += [0x64] + Array("solc".utf8) + [0x43, 0x00, 0x08, 0x1a]
        return body + cbor + [UInt8(cbor.count >> 8), UInt8(cbor.count & 0xff)]
    }

    @Test func disassemblesHexWithSelectorsAndMetadata() async throws {
        let hex = "0x" + contract.map { String(format: "%02x", $0) }.joined() + "\n"
        let report = try await inspect(Data(hex.utf8))
        #expect(report.format == "EVM bytecode")
        #expect(!report.incomplete)
        let header = rows(report, "header")
        #expect(header.contains("encoding = hex"))
        #expect(header.contains("jumpDests = 2"))
        #expect(header.contains("unknownOpcodes = 0"))
        #expect(header.contains("truncatedPush = false"))
        #expect(header.contains("metadataBytes = 53"))
        #expect(rows(report, "selectors") == ["0xa9059cbb", "0x70a08231"])
        #expect(rows(report, "metadata") == ["ipfs = 0x" + String(repeating: "12", count: 34), "solc = 0.8.26"])
        #expect(rows(report, "features").contains("SELFDESTRUCT = 1"))
        #expect(rows(report, "features").contains("PUSH0 = 1"))
        let instructions = rows(report, "instructions")
        #expect(instructions.first == "0x0000 PUSH1 0x80")
        #expect(instructions.contains("0x000c PUSH4 0xa9059cbb"))
        #expect(instructions.last == "0x0027 INVALID")
    }

    @Test func readsRawBinaryAndMarksTruncatedPushAndUnknownOpcodes() async throws {
        let report = try await inspect(Data([0x0c, 0x01, 0x7f, 0xaa, 0xbb]))
        let header = rows(report, "header")
        #expect(header.contains("encoding = binary"))
        #expect(header.contains("unknownOpcodes = 1"))
        #expect(header.contains("truncatedPush = true"))
        #expect(rows(report, "instructions") == ["0x0000 INVALID(0x0c)", "0x0001 ADD", "0x0002 PUSH32 0xaabb"])
        #expect(rows(report, "metadata").isEmpty)
    }

    @Test func reportsEOFWithoutDecodingAndRejectsBadHex() async throws {
        let eof = try await inspect(Data("ef0001010004".utf8))
        #expect(rows(eof, "header").contains("container = EOF"))
        #expect(eof.incomplete)
        await #expect(throws: CocoaError.self) { try await inspect(Data("0x6".utf8)) }
        await #expect(throws: CocoaError.self) { try await inspect(Data()) }
    }
}
