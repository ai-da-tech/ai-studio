import Foundation
import Testing
@testable import Databases

@Suite struct WireFormatTests {
    @Test func tdsPacketsAndTypes() {
        #expect(TDS.header(1, last: false, payload: 258, id: 3) == Data([1, 0, 1, 10, 0, 0, 3, 0]))
        #expect(TDS.packet(18, [7]) == Data([18, 1, 0, 9, 0, 0, 1, 0, 7]))
        #expect(TDS.string(utf16: TDS.utf16("Заказ № 1 📦")) == "Заказ № 1 📦")
        #expect(TDSValue.decimal(magnitude: 7, negative: true, scale: 3) == "-0.007")
        #expect(TDSValue.decimal(magnitude: 0, negative: true, scale: 2) == "0.00")
        #expect(TDSValue.date(daysSince1: 719162) == "1970-01-01")
        #expect(TDSValue.clock(36_610_005, scale: 4) == "01:01:01.0005")
    }

    @Test func scramSHA1ExampleAndRejectedReplies() throws {
        // RFC 5802, section 5.
        var client = DBSCRAM(hash: .sha1, user: "user", password: "pencil", nonce: "fyko+d2lbbFgONRv9qkxdawL")
        #expect(client.first == "n,,n=user,r=fyko+d2lbbFgONRv9qkxdawL")
        let answer = try client.final(for: "r=fyko+d2lbbFgONRv9qkxdawL3rfcNHYJY1ZVvWVs7j,s=QSXCR+Q6sek8bf92,i=4096")
        #expect(answer == "c=biws,r=fyko+d2lbbFgONRv9qkxdawL3rfcNHYJY1ZVvWVs7j,p=v0X8v3Bz2T0CJGbJQyF0X+HI4Ts=")
        #expect(client.verify("v=rmF9pqV8S7suAoZWja4dJRkFsKQ="))
        #expect(!client.verify("e=invalid-proof"))
        var other = DBSCRAM(hash: .sha256, user: "a,b=c", password: "sample", nonce: "test")
        #expect(other.first == "n,,n=a=2Cb=3Dc,r=test")
        #expect(throws: SQLFailure.self) { try other.final(for: "r=other,s=YQ==,i=4096") }
    }
}
