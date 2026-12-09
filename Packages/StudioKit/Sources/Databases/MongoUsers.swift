import Foundation

/// A MongoDB's users and roles, as the mongo-compass extension's Users & roles tab manages them (usersInfo, rolesInfo,
/// createUser, updateUser, grantRolesToUser, revokeRolesFromUser, dropUser), with custom roles as well: their
/// privileges and the roles they inherit, created from a mongosh array of privileges, dropped.
extension MongoSession {
    /// `readWrite@shop`.
    public struct RoleRef: Sendable, Hashable, Comparable, Identifiable {
        public var role: String
        public var db: String

        public init(role: String, db: String) {
            self.role = role
            self.db = db
        }

        public var id: String { "\(role)@\(db)" }
        public var text: String { id }

        public static func < (lhs: RoleRef, rhs: RoleRef) -> Bool { (lhs.db, lhs.role) < (rhs.db, rhs.role) }

        var bson: BSON { .document(["role": .string(role), "db": .string(db)]) }

        static func list(_ value: BSON?) -> [RoleRef] {
            (value?.array ?? []).compactMap { item in
                guard let document = item.document, let role = document["role"]?.stringValue, let db = document["db"]?.stringValue else { return nil }
                return RoleRef(role: role, db: db)
            }
        }

        /// `readWrite@shop, read` — a role without `@` belongs to `database`.
        public static func parse(_ text: String, database: String) -> [RoleRef] {
            text.split(separator: ",").compactMap { part in
                let trimmed = part.trimmingCharacters(in: .whitespaces)
                guard !trimmed.isEmpty else { return nil }
                let pieces = trimmed.split(separator: "@", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
                return RoleRef(role: pieces[0], db: pieces.count > 1 && !pieces[1].isEmpty ? pieces[1] : database)
            }
        }
    }

    public struct DatabaseUser: Sendable, Identifiable, Equatable {
        public var user: String
        public var db: String
        public var roles: [RoleRef]
        public var mechanisms: [String]
        /// Its customData in mongosh syntax, when it has some.
        public var customData: String?

        public var id: String { "\(user)@\(db)" }
    }

    /// What a privilege is about, as rolesInfo has it: `shop.orders`, `shop.*` (every collection of shop),
    /// `*.orders`, `*.*` (every database), the cluster or any resource.
    public struct Privilege: Sendable, Equatable {
        public var resource: String
        public var actions: [String]
    }

    public struct DatabaseRole: Sendable, Identifiable, Equatable {
        public var role: String
        public var db: String
        public var isBuiltin: Bool
        /// The roles it inherits.
        public var roles: [RoleRef]
        public var privileges: [Privilege]
        /// Privileges it has through the roles it inherits, when the server counted them.
        public var inheritedPrivileges: Int

        public var id: String { "\(role)@\(db)" }
        public var ref: RoleRef { RoleRef(role: role, db: db) }
    }

    /// Roles every database has.
    public static let databaseRoles = ["read", "readWrite", "dbAdmin", "dbOwner", "userAdmin"]
    /// Roles only admin has.
    public static let adminRoles = ["readAnyDatabase", "readWriteAnyDatabase", "userAdminAnyDatabase", "dbAdminAnyDatabase",
                                    "clusterMonitor", "clusterManager", "hostManager", "clusterAdmin", "backup", "restore", "root"]

    /// Every user of every database.
    public func users() async throws -> [DatabaseUser] {
        let reply = try await connected().run(["usersInfo": .document(["forAllDBs": .bool(true)])], database: "admin")
        return Self.users(reply)
    }

    static func users(_ reply: BSON.Document) -> [DatabaseUser] {
        (reply["users"]?.array ?? []).compactMap { item in
            guard let document = item.document, let user = document["user"]?.stringValue, let db = document["db"]?.stringValue else { return nil }
            let custom = document["customData"].flatMap { $0.document?.isEmpty == false ? $0.shell() : nil }
            return DatabaseUser(user: user, db: db, roles: RoleRef.list(document["roles"]).sorted(),
                                mechanisms: (document["mechanisms"]?.array ?? []).compactMap(\.stringValue), customData: custom)
        }
        .sorted { ($0.db, $0.user) < ($1.db, $1.user) }
    }

    /// The built-in roles (as admin has them) and the custom roles of `databases`, with their privileges.
    public func roles(in databases: [String]) async throws -> [DatabaseRole] {
        let client = try connected()
        var roles = Self.roles(try await client.run(["rolesInfo": .int32(1), "showPrivileges": .bool(true), "showBuiltinRoles": .bool(true)], database: "admin"))
        for database in databases where database != "admin" {
            try Task.checkCancellation()
            // A database the user may not read the roles of is left out, not the whole list.
            guard let reply = try? await client.run(["rolesInfo": .int32(1), "showPrivileges": .bool(true)], database: database) else { continue }
            roles += Self.roles(reply)
        }
        return roles.sorted { ($0.isBuiltin ? 1 : 0, $0.db, $0.role) < ($1.isBuiltin ? 1 : 0, $1.db, $1.role) }
    }

    static func roles(_ reply: BSON.Document) -> [DatabaseRole] {
        (reply["roles"]?.array ?? []).compactMap { item in
            guard let document = item.document, let role = document["role"]?.stringValue, let db = document["db"]?.stringValue else { return nil }
            let privileges = (document["privileges"]?.array ?? []).compactMap { privilege -> Privilege? in
                guard let privilege = privilege.document, let resource = privilege["resource"]?.document else { return nil }
                return Privilege(resource: Self.resource(resource), actions: (privilege["actions"]?.array ?? []).compactMap(\.stringValue).sorted())
            }
            return DatabaseRole(role: role, db: db, isBuiltin: document["isBuiltin"]?.boolValue ?? false,
                                roles: RoleRef.list(document["roles"]).sorted(), privileges: privileges,
                                inheritedPrivileges: document["inheritedPrivileges"]?.array?.count ?? 0)
        }
    }

    static func resource(_ resource: BSON.Document) -> String {
        if resource["cluster"]?.boolValue == true { return "cluster" }
        if resource["anyResource"]?.boolValue == true { return "any resource" }
        let db = resource["db"]?.stringValue ?? ""
        let collection = resource["collection"]?.stringValue ?? ""
        return (db.isEmpty ? "*" : db) + "." + (collection.isEmpty ? "*" : collection)
    }

    /// Who this connection is, and its roles.
    public func signedIn() async throws -> (users: [String], roles: [RoleRef]) {
        let reply = try await connected().run(["connectionStatus": .int32(1)], database: "admin")
        let info = reply["authInfo"]?.document
        let users = (info?["authenticatedUsers"]?.array ?? []).compactMap { item -> String? in
            guard let document = item.document, let user = document["user"]?.stringValue, let db = document["db"]?.stringValue else { return nil }
            return "\(user)@\(db)"
        }
        return (users, RoleRef.list(info?["authenticatedUserRoles"]).sorted())
    }

    public static func problem(withUserName name: String) -> String? {
        let trimmed = name.trimmingCharacters(in: .whitespaces)
        if trimmed.isEmpty { return String(localized: "Type a name.") }
        if trimmed != name { return String(localized: "A name can't start or end with a space.") }
        if name.contains("\0") { return String(localized: "A name can't hold a null character.") }
        return nil
    }

    public static func problem(withRoleName name: String) -> String? {
        if let problem = problem(withUserName: name) { return problem }
        if name.contains("@") { return String(localized: "A role's name can't hold “@”.") }
        return nil
    }

    /// A password that's easy to copy: 24 letters and digits, about 140 bits.
    public static func generatedPassword() -> String {
        let alphabet = Array("abcdefghijkmnopqrstuvwxyzABCDEFGHJKLMNPQRSTUVWXYZ23456789")
        var generator = SystemRandomNumberGenerator()
        return String((0..<24).map { _ in alphabet[Int.random(in: 0..<alphabet.count, using: &generator)] })
    }

    public func createUser(_ user: String, in database: String, password: String, roles: [RoleRef]) async throws {
        _ = try await connected().run(["createUser": .string(user), "pwd": .string(password), "roles": .array(roles.map(\.bson))], database: database)
    }

    public func changePassword(of user: String, in database: String, to password: String) async throws {
        _ = try await connected().run(["updateUser": .string(user), "pwd": .string(password)], database: database)
    }

    public func grant(_ roles: [RoleRef], to user: String, in database: String) async throws {
        _ = try await connected().run(["grantRolesToUser": .string(user), "roles": .array(roles.map(\.bson))], database: database)
    }

    public func revoke(_ roles: [RoleRef], from user: String, in database: String) async throws {
        _ = try await connected().run(["revokeRolesFromUser": .string(user), "roles": .array(roles.map(\.bson))], database: database)
    }

    public func dropUser(_ user: String, in database: String) async throws {
        _ = try await connected().run(["dropUser": .string(user)], database: database)
    }

    /// `privileges` as mongosh writes them: `[{ resource: { db: "shop", collection: "" }, actions: ["find"] }]`.
    public func createRole(_ role: String, in database: String, privileges: String, inherits roles: [RoleRef]) async throws {
        let list = try MongoShell.document(privileges, fallback: .array([]))
        guard case .array = list else { throw MongoShell.ParseError(message: String(localized: "Privileges must be an array.")) }
        _ = try await connected().run(["createRole": .string(role), "privileges": list, "roles": .array(roles.map(\.bson))], database: database)
    }

    public func dropRole(_ role: String, in database: String) async throws {
        _ = try await connected().run(["dropRole": .string(role)], database: database)
    }
}
