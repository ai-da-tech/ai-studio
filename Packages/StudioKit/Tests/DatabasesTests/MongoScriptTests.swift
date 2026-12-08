import Foundation
import Testing
@testable import Databases

/// A mongosh script runs as a query does: its last expression's value is what is shown.
@Suite struct MongoScriptTests {
    @Test func theLastExpressionIsSplitOff() {
        #expect(MongoScript.splitLast("db.orders.find({})").last == "db.orders.find({})")
        let two = MongoScript.splitLast("const c = 'orders';\ndb.getCollection(c).find({ a: 1 })")
        #expect(two.body == "const c = 'orders';\n")
        #expect(two.last == "db.getCollection(c).find({ a: 1 })")
        // A chain across lines, and an object across lines, are one statement.
        #expect(MongoScript.splitLast("db.orders\n  .find({\n    a: 1\n  })\n  .limit(2);\n").last == "db.orders\n  .find({\n    a: 1\n  })\n  .limit(2)")
        // A semicolon or a line break in a string doesn't end it.
        #expect(MongoScript.splitLast("db.x.find({ s: \"a;\\nb\" })").last == "db.x.find({ s: \"a;\\nb\" })")
        // A declaration or a loop at the end shows nothing.
        #expect(MongoScript.splitLast("db.x.find()\nconst n = 1").last == nil)
        #expect(MongoScript.splitLast("for (const d of db.x.find()) { print(d) }").last == nil)
        #expect(MongoScript.splitLast("// nothing").last == nil)
        #expect(MongoScript.splitLast("db.x.countDocuments() // how many").last == "db.x.countDocuments() // how many")
    }

    @Test func theURIStaysOffTheCommandLine() {
        let launch = MongoScript.launch("/opt/homebrew/bin/mongosh", uri: "mongodb://u:secret@h/", database: "shop", script: "db.x.find()")
        #expect(!launch.arguments.joined().contains("secret"))
        #expect(launch.environment.values.contains("mongodb://u:secret@h/"))
        #expect(launch.arguments.contains("--json=canonical"))
        let script = launch.arguments.last ?? ""
        #expect(script.contains(".getSiblingDB(\"shop\")"))
        #expect(script.contains("let __studioResult = (db.x.find()\n);"))
    }

    @Test func documentsValuesAndErrorsAreTold() {
        let documents = MongoScript.outcome(output: "[{\"_id\": {\"$oid\": \"000000000000000000000000\"}, \"a\": {\"$numberInt\": \"1\"}}]", errors: "", status: 0)
        guard case .documents(let found) = documents else { Issue.record("not documents: \(documents)"); return }
        #expect(found.count == 1 && found[0].fields.map(\.key) == ["_id", "a"])
        #expect(MongoScript.outcome(output: "{\"$numberInt\": \"3\"}", errors: "", status: 0) != .done)
        #expect(MongoScript.outcome(output: "", errors: "", status: 0) == .done)
        #expect(MongoScript.outcome(output: "{\"message\": \"boom\", \"name\": \"Error\"}", errors: "", status: 1) == .failed("boom"))
    }

    @Test func writesAreTold() {
        #expect(!MongoScript.mayWrite("db.orders.find({ status: 'new' }).limit(5)"))
        #expect(!MongoScript.mayWrite("db.orders.aggregate([{ $match: { a: 1 } }])"))
        #expect(!MongoScript.mayWrite("db.orders.countDocuments()"))
        #expect(MongoScript.mayWrite("db.orders.updateMany({}, { $set: { a: 1 } })"))
        #expect(MongoScript.mayWrite("db.orders.insertOne({ a: 1 })"))
        #expect(MongoScript.mayWrite("db.orders.drop()"))
        #expect(MongoScript.mayWrite("db.orders.aggregate([{ $out: 'copy' }])"))
        #expect(MongoScript.mayWrite("db.runCommand({ ping: 1 })"))
    }
}
