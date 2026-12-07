import Foundation
import Testing
@testable import Databases

@Suite struct MongoCommandLineTests {
    @Test func findsTheProgramsOnThePath() {
        #expect(MongoCommandLine.find(.mongosh, path: "/nope:/opt/homebrew/bin") { $0 == "/opt/homebrew/bin/mongosh" } == "/opt/homebrew/bin/mongosh")
        #expect(MongoCommandLine.find(.mongodump, path: "/nope") { _ in false } == nil)
    }

    @Test func keepsTheConnectionStringOffTheCommandLine() throws {
        let uri = "mongodb://user:s3cret@host:27017/admin"
        let shell = MongoCommandLine.shell("/bin/mongosh", uri: uri, database: "shop\"s")
        #expect(shell.arguments == ["--nodb", "--shell", "--eval", #"db = connect(process.env.AI_STUDIO_MONGO_URI).getSiblingDB("shop\"s"); undefined"#])
        #expect(shell.environment == ["AI_STUDIO_MONGO_URI": uri])
        #expect(!shell.arguments.joined().contains("s3cret"))

        let config = try MongoCommandLine.writeConfig(uri: uri)
        defer { try? FileManager.default.removeItem(at: config) }
        #expect(try String(contentsOf: config, encoding: .utf8) == "uri: \"mongodb://user:s3cret@host:27017/?authSource=admin\"\n")
        let permissions = try FileManager.default.attributesOfItem(atPath: config.path(percentEncoded: false))[.posixPermissions] as? Int
        #expect(permissions == 0o600)

        let dump = MongoCommandLine.dump("/bin/mongodump", config: config, database: "shop", collection: "orders", to: URL(filePath: "/tmp/shop.archive.gz"))
        #expect(dump.executable == "/bin/sh")
        #expect(Array(dump.arguments.dropFirst(3)) == ["/bin/mongodump", "--config=" + config.path(percentEncoded: false), "--db=shop",
                                                       "--collection=orders", "--archive=/tmp/shop.archive.gz", "--gzip"])
        #expect(dump.environment["AI_STUDIO_MONGO_CONFIG"] == config.path(percentEncoded: false))
        #expect(!dump.arguments.joined().contains("s3cret"))

        let restore = MongoCommandLine.restore("/bin/mongorestore", config: config, from: URL(filePath: "/tmp/dump"), isFolder: true,
                                               database: "shop", as: "shop_copy", drop: true)
        #expect(Array(restore.arguments.dropFirst(5)) == ["--nsInclude=shop.*", "--nsFrom=shop.*", "--nsTo=shop_copy.*", "--drop", "--dir=/tmp/dump"])
        let archive = MongoCommandLine.restore("/bin/mongorestore", config: config, from: URL(filePath: "/tmp/a.gz"), isFolder: false)
        #expect(archive.arguments.suffix(2) == ["--archive=/tmp/a.gz", "--gzip"])
    }

    @Test func leavesTheDatabaseOutForTheTools() {
        #expect(MongoCommandLine.withoutDatabase("mongodb://u:p@a:1,b:2/admin?replicaSet=rs") == "mongodb://u:p@a:1,b:2/?replicaSet=rs&authSource=admin")
        #expect(MongoCommandLine.withoutDatabase("mongodb://a/shop?authSource=admin") == "mongodb://a/?authSource=admin")
        #expect(MongoCommandLine.withoutDatabase("mongodb+srv://c.example.net/?retryWrites=true") == "mongodb+srv://c.example.net/?retryWrites=true")
        #expect(MongoCommandLine.withoutDatabase("mongodb://a:27017") == "mongodb://a:27017")
    }

    @Test func runsTheToolAndDeletesTheConfiguration() async throws {
        let config = try MongoCommandLine.writeConfig(uri: "mongodb://x")
        let launch = MongoCommandLine.wrapped("/bin/echo", ["hello"], config: config)
        let process = Process()
        process.executableURL = URL(filePath: launch.executable)
        process.arguments = launch.arguments
        process.environment = launch.environment
        let pipe = Pipe()
        process.standardOutput = pipe
        try process.run()
        process.waitUntilExit()
        let output = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        #expect(output == "hello\n\n[done]\n")
        #expect(!FileManager.default.fileExists(atPath: config.path(percentEncoded: false)))
    }

    @Test func readsTheDocumentsOfAFile() throws {
        #expect(try MongoSession.documents(inFile: #"[{"a": 1}, {"_id": {"$oid": "507f1f77bcf86cd799439011"}, "b": "x"}]"#).count == 2)
        #expect(try MongoSession.documents(inFile: "{a: 1}\n{b: 2}\n\n{c: 3}\n").count == 3)
        let one = try MongoSession.documents(inFile: "{\n  \"a\": 1,\n  \"b\": 2\n}")
        #expect(one.count == 1 && one[0].document?.keys == ["a", "b"])
        #expect(try MongoSession.documents(inFile: "  ").isEmpty)
    }
}
