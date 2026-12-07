@testable import Databases
import Foundation
import Testing

@Test func bsonRoundTripsEveryType() throws {
    let document: BSON.Document = [
        "double": .double(1.5), "string": .string("Иван"), "doc": .document(["a": .int32(1)]), "array": .array([.int32(1), .string("x")]),
        "binary": .binary(subtype: 0, data: Data([1, 2])), "undefined": .undefined, "oid": .objectId(Data(hex: "507f1f77bcf86cd799439011")!),
        "bool": .bool(true), "date": .date(1_700_000_000_123), "null": .null, "regex": .regex(pattern: "^a", options: "i"),
        "code": .javascript("x"), "int32": .int32(-5), "ts": .timestamp(t: 10, i: 2), "int64": .int64(1 << 40),
        "decimal": Decimal128.parse("1.25")!, "min": .minKey, "max": .maxKey
    ]
    #expect(try BSON.Document.decode(document.encoded()) == document)
    // {"hello": "world"} from the BSON specification.
    let hello: BSON.Document = ["hello": .string("world")]
    #expect(hello.encoded() == Data([0x16, 0, 0, 0, 0x02, 0x68, 0x65, 0x6C, 0x6C, 0x6F, 0x00, 0x06, 0, 0, 0, 0x77, 0x6F, 0x72, 0x6C, 0x64, 0x00, 0x00]))
}

@Test func decimal128ReadsAndWritesAsTheSpecificationSays() {
    for text in ["0", "1.25", "-0.001", "1E+3", "12345678901234567890123456789012.34", "1.0E-7", "Infinity", "NaN"] {
        #expect(Decimal128.parse(text).flatMap { Decimal128.string($0) } == text)
    }
    #expect(Decimal128.parse("1000").flatMap { Decimal128.string($0) } == "1000")
}

@Test func valuesWriteAsCanonicalExtendedJSONAndAsMongoshDoes() {
    let document: BSON.Document = ["_id": .objectId(Data(hex: "507f1f77bcf86cd799439011")!), "n": .int32(3), "d": .double(2), "x": .double(0.1),
                                   "l": .int64(7), "when": .date(0), "re": .regex(pattern: "a/b", options: "i"), "u": .binary(subtype: 4, data: Data(count: 16))]
    #expect(document.canonicalEJSON == #"{"_id":{"$oid":"507f1f77bcf86cd799439011"},"n":{"$numberInt":"3"},"d":{"$numberDouble":"2.0"},"x":{"$numberDouble":"0.1"},"l":{"$numberLong":"7"},"when":{"$date":{"$numberLong":"0"}},"re":{"$regularExpression":{"pattern":"a/b","options":"i"}},"u":{"$binary":{"base64":"AAAAAAAAAAAAAAAAAAAAAA==","subType":"04"}}}"#)
    #expect(BSON.document(["a": .int32(1), "b c": .string("x")]).shell() == #"{ a: 1, "b c": "x" }"#)
    #expect(document.shell().contains(#"ObjectId("507f1f77bcf86cd799439011")"#))
    #expect(document.shell().contains(#"ISODate("1970-01-01T00:00:00.000Z")"#))
    #expect(document.shell().contains("re: /a\\/b/i"))
    #expect(document.shell().contains(#"u: UUID("00000000-0000-0000-0000-000000000000")"#))
    #expect(document.shell().contains("d: Double(2)") && document.shell().contains("x: 0.1"))
    #expect(BSON.fromEJSON(document.canonicalEJSON) == .document(document))
    #expect(JSNumber.format(1e21) == "1e+21" && JSNumber.format(1e-7) == "1e-7" && JSNumber.format(123.456) == "123.456" && JSNumber.format(0.000001) == "0.000001")
}

@Test func mongoshSyntaxReadsAsTheExtensionReadsIt() throws {
    let parsed = try MongoShell.document("""
        { _id: ObjectId("507f1f77bcf86cd799439011"), // a comment
          when: ISODate("2024-01-02T03:04:05Z"), n: NumberLong(12), big: NumberLong("9007199254740993"), i: NumberInt("7"),
          d: Double(1), price: NumberDecimal("9.99"), name: /^ann/i, 'quoted key': "it's", tags: ["a", 'b'], neg: -1, sum: 1 + 2 * 3,
          later: new Date(0), ts: Timestamp({ t: 1, i: 2 }), u: UUID("00000000-0000-0000-0000-000000000001"), $or: [{ a: { $gt: 1.5 } }],
          hex: ObjectId.createFromHexString("507f1f77bcf86cd799439011"), at: new Date(1000).getTime(), min: MinKey(), s: `x${1 + 1}` }
        """)
    let document = try #require(parsed.document)
    #expect(document["_id"] == .objectId(Data(hex: "507f1f77bcf86cd799439011")!))
    #expect(document["when"] == .date(1_704_164_645_000))
    #expect(document["n"] == .int64(12) && document["big"] == .int64(9_007_199_254_740_993) && document["i"] == .int32(7))
    #expect(document["d"] == .double(1) && document["price"] == Decimal128.parse("9.99"))
    #expect(document["name"] == .regex(pattern: "^ann", options: "i"))
    #expect(document["quoted key"] == .string("it's") && document["tags"] == .array([.string("a"), .string("b")]))
    #expect(document["neg"] == .int32(-1) && document["sum"] == .int32(7) && document["later"] == .date(0))
    #expect(document["ts"] == .timestamp(t: 1, i: 2) && document["at"] == .int32(1000) && document["min"] == .minKey && document["s"] == .string("x2"))
    #expect(document["$or"] == .array([.document(["a": .document(["$gt": .double(1.5)])])]))
    #expect(try MongoShell.document(#"{"_id": {"$oid": "507f1f77bcf86cd799439011"}, "n": 1}"#) == .document(["_id": .objectId(Data(hex: "507f1f77bcf86cd799439011")!), "n": .int32(1)]))
    #expect(try MongoShell.document("") == .document([:]))
    #expect(try MongoShell.sort("-age") == .document(["age": .int32(-1)]))
    #expect(try MongoShell.pipeline("[{ $match: { a: 1 } }, { $limit: 2 }]").count == 2)
    #expect(throws: MongoShell.ParseError.self) { try MongoShell.document("{ a: process.exit() }") }
    #expect(throws: MongoShell.ParseError.self) { try MongoShell.document("{ a: 1 } junk") }
    #expect(throws: MongoShell.ParseError.self) { try MongoShell.document("42") }
    // What the formatter writes, the parser reads back to the same types.
    let original: BSON = .document(["a": .double(2), "b": .int64(5), "c": Decimal128.parse("1.5")!, "d": .date(1_700_000_000_000), "e": .binary(subtype: 0, data: Data([9]))])
    #expect(try MongoShell.document(original.shell()) == original)
}
