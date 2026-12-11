import Foundation
import Testing
@testable import Databases

@Suite struct MongoSyntaxTests {
    private func roles(_ text: String) -> [(String, MongoSyntax.Role)] {
        let ns = text as NSString
        return MongoSyntax.tokens(in: text).map { (ns.substring(with: $0.range), $0.role) }
    }

    @Test func colorsADocumentByItsTypes() {
        let found = roles(#"{ _id: ObjectId("6b1b"), "Name": "a \"b\"", n: 20, x: -1.5e3, ok: true, at: ISODate("2026-12-11T09:44:04Z"), none: null }"#)
        #expect(found.map(\.0) == ["_id", #"ObjectId("6b1b")"#, #""Name""#, #""a \"b\"""#, "n", "20", "x", "-1.5e3", "ok", "true", "at", #"ISODate("2026-12-11T09:44:04Z")"#, "none", "null"])
        #expect(found.map(\.1) == [.key, .value(.objectId), .key, .value(.string), .key, .value(.int32), .key, .value(.double), .key, .value(.bool), .key, .value(.date), .key, .value(.null)])
    }

    @Test func colorsAPipeline() {
        let found = roles("[ { $match: { n: { $gt: 1 } } }, // only big\n { $group: { _id: \"$Status\", at: new Date(1) } } ]")
        #expect(found.contains { $0 == ("$match", .operator) })
        #expect(found.contains { $0 == ("$gt", .operator) })
        #expect(found.contains { $0 == ("// only big", .comment) })
        #expect(found.contains { $0 == ("\"$Status\"", .value(.string)) })
        #expect(found.contains { $0 == ("new Date(1)", .value(.date)) })
    }
}
