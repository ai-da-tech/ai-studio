import Foundation

// The MongoDB MCP server's status, slow-operation and error tools: commands that only read the server's state.

extension MongoSession {
    /// The commands `diagnostic` sends; any other is refused, so nothing sent through it changes the server.
    public static let diagnosticCommands: Set<String> = [
        "serverStatus", "replSetGetStatus", "listShards", "balancerStatus", "getLog", "currentOp", "find", "profile", "buildInfo",
    ]

    /// A command that only reads, sent as it is; `profile` only with level -1, which reads the level.
    public func diagnostic(_ command: BSON.Document, database: String = "admin") async throws -> BSON.Document {
        guard let name = command.keys.first, Self.diagnosticCommands.contains(name) else {
            throw MongoError(code: 0, message: "\(command.keys.first ?? "That") isn't a command that only reads the server's state.")
        }
        if name == "profile", command["profile"]?.number != -1 {
            throw MongoError(code: 0, message: "profile changes the profiling level unless it is -1.")
        }
        return try await connected().run(command, database: database)
    }
}
