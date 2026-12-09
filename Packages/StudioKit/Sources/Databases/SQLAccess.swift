import Foundation

// Users and roles of the SQL databases: PostgreSQL's roles (a user being a role that signs in), MySQL's and MariaDB's
// accounts and roles, ClickHouse's users and roles, SQL Server's logins and server roles with the users and roles of the
// connection's database — read into one shape, changed with each engine's own statements.

/// A user or a role of a SQL database.
public struct SQLAccount: Sendable, Identifiable, Hashable {
    public enum Kind: Sendable, Hashable { case user, role }

    /// PostgreSQL's role attributes, set with ALTER ROLE.
    public enum Flag: String, Sendable, Hashable, CaseIterable {
        case login, superuser, createdb, createrole, replication, bypassrls, inherit

        public var keyword: String { rawValue.uppercased() }
    }

    public var name: String
    /// MySQL's host part of `'name'@'host'`; nil elsewhere, and for MariaDB's roles.
    public var host: String?
    public var kind: Kind
    /// The server's own: PostgreSQL's pg_* roles, MySQL's mysql.* accounts.
    public var builtin = false
    /// MySQL's ACCOUNT LOCK; PostgreSQL's users that may not sign in are its NOLOGIN roles instead.
    public var locked = false
    /// PostgreSQL's attributes that are on.
    public var flags: Set<Flag> = []
    /// The roles granted to it, by id.
    public var memberOf: [String] = []
    /// What else the server says of it: how it signs in, limits, where it is defined.
    public var facts: [(String, String)] = []
    /// False for ClickHouse's users of users.xml, which only the server's configuration changes.
    public var editable = true
    /// SQL Server: the database a role or a user without a login belongs to; nil for logins and server roles.
    public var database: String?
    /// SQL Server: a login's user in the connection's database, which the database's rights and roles go to.
    public var databaseUser: String?
    /// False where the server doesn't keep its password: SQL Server's Windows and Entra logins, users without a login.
    public var hasPassword = true

    public var id: String {
        if let database { return "\(database).\(name)" }
        return host.map { "\(name)@\($0)" } ?? name
    }

    public init(name: String, host: String? = nil, kind: Kind) {
        self.name = name
        self.host = host
        self.kind = kind
    }

    public static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.id == rhs.id && lhs.kind == rhs.kind && lhs.builtin == rhs.builtin && lhs.locked == rhs.locked && lhs.flags == rhs.flags
            && lhs.memberOf == rhs.memberOf && lhs.editable == rhs.editable && lhs.databaseUser == rhs.databaseUser
            && lhs.hasPassword == rhs.hasPassword && lhs.facts.map { $0.0 + "\u{1}" + $0.1 } == rhs.facts.map { $0.0 + "\u{1}" + $0.1 }
    }

    public func hash(into hasher: inout Hasher) { hasher.combine(id) }
}

/// A database's users and roles and who AI Studio is signed in as.
public struct SQLAccess: Sendable, Equatable {
    public var accounts: [SQLAccount] = []
    /// The account of this connection, by id.
    public var signedIn = ""

    public init() {}

    public var users: [SQLAccount] { accounts.filter { $0.kind == .user } }
    public var roles: [SQLAccount] { accounts.filter { $0.kind == .role } }
    public func account(_ id: String) -> SQLAccount? { accounts.first { $0.id == id } }
    /// Those the role is granted to.
    public func members(of role: SQLAccount) -> [SQLAccount] { accounts.filter { $0.memberOf.contains(role.id) } }
}

/// The statements that change users, roles and rights, each engine's own; written here so they can be checked alone.
public struct SQLAccessStatements: Sendable {
    public enum Dialect: Sendable { case postgres, mysql, mariadb, clickhouse, sqlserver }

    public let dialect: Dialect

    public init(_ dialect: Dialect) { self.dialect = dialect }

    /// What a grant may be on, as the engine names it.
    public enum Target: String, Sendable, CaseIterable, Identifiable {
        case table, schemaTables, schema, database, everything
        public var id: String { rawValue }
    }

    public var targets: [Target] {
        switch dialect {
        case .postgres: [.table, .schemaTables, .schema, .database]
        case .sqlserver: [.table, .schema, .database]
        default: [.table, .database, .everything]
        }
    }

    /// The privileges usually granted on a target; others may be typed.
    public func privileges(on target: Target) -> [String] {
        switch (dialect, target) {
        case (.postgres, .table), (.postgres, .schemaTables): ["SELECT", "INSERT", "UPDATE", "DELETE", "TRUNCATE", "REFERENCES", "TRIGGER"]
        case (.postgres, .schema): ["USAGE", "CREATE"]
        case (.postgres, _): ["CONNECT", "CREATE", "TEMPORARY"]
        case (.clickhouse, _): ["SELECT", "INSERT", "ALTER", "CREATE", "DROP", "TRUNCATE", "OPTIMIZE", "SHOW"]
        case (.sqlserver, .table): ["SELECT", "INSERT", "UPDATE", "DELETE", "REFERENCES", "ALTER", "VIEW DEFINITION", "CONTROL"]
        case (.sqlserver, .database):
            ["CONNECT", "CREATE TABLE", "CREATE VIEW", "CREATE PROCEDURE", "CREATE FUNCTION", "CREATE SCHEMA", "BACKUP DATABASE",
             "SHOWPLAN", "VIEW DEFINITION", "VIEW DATABASE STATE", "ALTER", "CONTROL"]
        case (.sqlserver, _): ["SELECT", "INSERT", "UPDATE", "DELETE", "EXECUTE", "REFERENCES", "ALTER", "VIEW DEFINITION", "CONTROL"]
        case (_, .table): ["SELECT", "INSERT", "UPDATE", "DELETE", "CREATE", "DROP", "ALTER", "INDEX", "TRIGGER", "REFERENCES"]
        default: ["SELECT", "INSERT", "UPDATE", "DELETE", "CREATE", "DROP", "ALTER", "INDEX", "EXECUTE", "CREATE VIEW", "SHOW VIEW", "TRIGGER", "EVENT"]
        }
    }

    /// An example of the target's name, for the field.
    public func example(of target: Target) -> String {
        switch target {
        case .table: dialect == .postgres ? "public.orders" : dialect == .sqlserver ? "dbo.orders" : "shop.orders"
        case .schemaTables, .schema: dialect == .sqlserver ? "dbo" : "public"
        case .database: "shop"
        case .everything: "*.*"
        }
    }

    // MARK: Names and text

    /// A name as an identifier: PostgreSQL's in double quotes unless plain lower case, the others' in backticks.
    public func identifier(_ name: String) -> String {
        switch dialect {
        case .postgres:
            let plain = name.first.map { $0 == "_" || ($0.isLowercase && $0.isASCII) } == true
                && name.allSatisfy { $0 == "_" || ($0.isASCII && ($0.isLowercase || $0.isNumber)) }
                && !Self.reserved.contains(name)
            return plain ? name : "\"" + name.replacingOccurrences(of: "\"", with: "\"\"") + "\""
        case .sqlserver:
            return "[" + name.replacingOccurrences(of: "]", with: "]]") + "]"
        default:
            return "`" + name.replacingOccurrences(of: "`", with: "``") + "`"
        }
    }

    private static let reserved: Set<String> = ["user", "all", "group", "table", "select", "order", "default", "current_user", "session_user", "grant", "to", "from"]

    /// A name as typed — `public.orders`, `"Mixed"."Case"`, `shop.*` — its parts quoted unless they are already, or `*`.
    public func object(_ text: String) -> String {
        var parts: [String] = []
        var current = ""
        var quote: Character?
        for character in text.trimmingCharacters(in: .whitespaces) {
            if let open = quote {
                current.append(character)
                if character == (open == "`" ? "`" : open == "[" ? "]" : "\"") { quote = nil }
            } else if character == "\"" || character == "`" || (character == "[" && dialect == .sqlserver) {
                quote = character
                current.append(character)
            } else if character == "." {
                parts.append(current)
                current = ""
            } else {
                current.append(character)
            }
        }
        parts.append(current)
        return parts.map { part in
            let part = part.trimmingCharacters(in: .whitespaces)
            if part == "*" || part.hasPrefix("\"") || part.hasPrefix("`") || (part.hasPrefix("[") && dialect == .sqlserver) { return part }
            return identifier(part)
        }.joined(separator: ".")
    }

    /// Text as a string literal; MySQL and ClickHouse read backslashes as escapes, PostgreSQL and SQL Server don't,
    /// and SQL Server's is N'…', so a name in any script survives.
    public func literal(_ text: String) -> String {
        var text = text
        if dialect != .postgres, dialect != .sqlserver { text = text.replacingOccurrences(of: "\\", with: "\\\\") }
        return (dialect == .sqlserver ? "N'" : "'") + text.replacingOccurrences(of: "'", with: "''") + "'"
    }

    /// Whom a database's rights and roles go to: SQL Server's login's user in the database, the account elsewhere.
    public func principal(_ account: SQLAccount) -> String {
        dialect == .sqlserver ? identifier(account.databaseUser ?? account.name) : self.account(account)
    }

    /// SQL Server: a login without a user in the database gets one, named as the login, before rights or roles there.
    private func userFirst(_ account: SQLAccount) -> String {
        guard dialect == .sqlserver, account.kind == .user, account.database == nil, account.databaseUser == nil else { return "" }
        return "CREATE USER \(identifier(account.name)) FOR LOGIN \(identifier(account.name)); "
    }

    /// Whether the role can be granted to the account: SQL Server keeps the server's roles and a database's apart.
    public func canGrant(_ role: SQLAccount, to account: SQLAccount) -> Bool {
        guard dialect == .sqlserver else { return true }
        return role.database == nil ? account.database == nil : !(account.kind == .role && account.database == nil)
    }

    /// The account as statements name it: `'name'@'host'` in MySQL, a role of MariaDB by its name.
    public func account(_ account: SQLAccount) -> String {
        switch dialect {
        case .mysql, .mariadb:
            if let host = account.host { return literal(account.name) + "@" + literal(host) }
            return literal(account.name)
        default:
            return identifier(account.name)
        }
    }

    // MARK: Statements

    public func createUser(_ name: String, host: String?, password: String, flags: Set<SQLAccount.Flag> = []) -> String {
        switch dialect {
        case .postgres:
            let options = (flags.union([.login])).sorted { $0.rawValue < $1.rawValue }.map(\.keyword).joined(separator: " ")
            return "CREATE ROLE \(identifier(name)) WITH \(options) PASSWORD \(literal(password))"
        case .mysql, .mariadb:
            return "CREATE USER \(literal(name))@\(literal(host ?? "%")) IDENTIFIED BY \(literal(password))"
        case .clickhouse:
            return "CREATE USER \(identifier(name)) IDENTIFIED WITH sha256_password BY \(literal(password))"
        case .sqlserver:
            // A login on the server and its user in the connection's database, as SSMS's New Login with a mapping.
            return "CREATE LOGIN \(identifier(name)) WITH PASSWORD = \(literal(password)); CREATE USER \(identifier(name)) FOR LOGIN \(identifier(name))"
        }
    }

    public func createRole(_ name: String) -> String {
        switch dialect {
        case .postgres: "CREATE ROLE \(identifier(name)) NOLOGIN"
        case .mysql, .mariadb: "CREATE ROLE \(literal(name))"
        case .clickhouse, .sqlserver: "CREATE ROLE \(identifier(name))"
        }
    }

    public func drop(_ account: SQLAccount) -> String {
        if dialect == .sqlserver {
            switch (account.kind, account.database) {
            case (.role, nil): return "DROP SERVER ROLE \(identifier(account.name))"
            case (.role, _): return "DROP ROLE \(identifier(account.name))"
            case (.user, nil): return (account.databaseUser.map { "DROP USER \(identifier($0)); " } ?? "") + "DROP LOGIN \(identifier(account.name))"
            case (.user, _): return "DROP USER \(identifier(account.name))"
            }
        }
        let what = dialect == .postgres || account.kind == .role ? "ROLE" : "USER"
        return "DROP \(what) \(self.account(account))"
    }

    public func password(of account: SQLAccount, _ password: String) -> String {
        switch dialect {
        case .postgres: "ALTER ROLE \(self.account(account)) PASSWORD \(literal(password))"
        case .mysql, .mariadb: "ALTER USER \(self.account(account)) IDENTIFIED BY \(literal(password))"
        case .clickhouse: "ALTER USER \(self.account(account)) IDENTIFIED WITH sha256_password BY \(literal(password))"
        case .sqlserver: "ALTER \(account.database == nil ? "LOGIN" : "USER") \(self.account(account)) WITH PASSWORD = \(literal(password))"
        }
    }

    /// PostgreSQL's attribute on or off: `ALTER ROLE x NOSUPERUSER`.
    public func set(_ flag: SQLAccount.Flag, _ on: Bool, of account: SQLAccount) -> String {
        "ALTER ROLE \(self.account(account)) \(on ? "" : "NO")\(flag.keyword)"
    }

    /// MySQL's account lock; SQL Server's login disabled.
    public func lock(_ account: SQLAccount, _ locked: Bool) -> String {
        if dialect == .sqlserver { return "ALTER LOGIN \(self.account(account)) \(locked ? "DISABLE" : "ENABLE")" }
        return "ALTER USER \(self.account(account)) ACCOUNT \(locked ? "LOCK" : "UNLOCK")"
    }

    public func grant(_ role: SQLAccount, to account: SQLAccount) -> String {
        if dialect == .sqlserver {
            if role.database == nil { return "ALTER SERVER ROLE \(identifier(role.name)) ADD MEMBER \(identifier(account.name))" }
            return userFirst(account) + "ALTER ROLE \(identifier(role.name)) ADD MEMBER \(principal(account))"
        }
        return "GRANT \(self.account(role)) TO \(self.account(account))"
    }

    /// What makes granted roles count at sign-in: MySQL's roles are off until made default, MariaDB takes one default role.
    public func activate(_ roles: [SQLAccount], of account: SQLAccount) -> [String] {
        switch dialect {
        case .mysql: roles.isEmpty ? [] : ["SET DEFAULT ROLE ALL TO \(self.account(account))"]
        case .mariadb: roles.count == 1 ? ["SET DEFAULT ROLE \(self.account(roles[0])) FOR \(self.account(account))"] : []
        default: []
        }
    }

    public func revoke(_ role: SQLAccount, from account: SQLAccount) -> String {
        if dialect == .sqlserver {
            if role.database == nil { return "ALTER SERVER ROLE \(identifier(role.name)) DROP MEMBER \(identifier(account.name))" }
            return "ALTER ROLE \(identifier(role.name)) DROP MEMBER \(principal(account))"
        }
        return "REVOKE \(self.account(role)) FROM \(self.account(account))"
    }

    /// Privileges on a target: `GRANT SELECT, INSERT ON TABLE public.orders TO x`.
    public func grant(_ privileges: [String], on target: Target, _ name: String, to account: SQLAccount, grantable: Bool) -> String {
        let on: String = switch (dialect, target) {
        case (.postgres, .table): "TABLE " + object(name)
        case (.postgres, .schemaTables): "ALL TABLES IN SCHEMA " + object(name)
        case (.postgres, .schema): "SCHEMA " + object(name)
        case (.postgres, _): "DATABASE " + object(name)
        case (.sqlserver, .table): "OBJECT::" + object(name)
        case (.sqlserver, .schema), (.sqlserver, .schemaTables): "SCHEMA::" + object(name)
        case (.sqlserver, _): ""
        case (_, .everything): "*.*"
        case (_, .database): object(name) + ".*"
        default: object(name)
        }
        let clause = on.isEmpty ? "" : " ON " + on
        return userFirst(account) + "GRANT \(privileges.joined(separator: ", "))\(clause) TO \(principal(account))" + (grantable ? " WITH GRANT OPTION" : "")
    }

    /// What undoes a grant as SHOW GRANTS writes it; nil for what can't be revoked (MySQL's USAGE) or isn't a grant.
    public static func revoking(_ grant: String) -> String? {
        var text = grant.trimmingCharacters(in: .whitespacesAndNewlines)
        guard text.uppercased().hasPrefix("GRANT ") else { return nil }
        if text.uppercased().hasPrefix("GRANT USAGE ON *.*") { return nil }
        var optioned = false
        for option in [" WITH GRANT OPTION", " WITH ADMIN OPTION"] where text.uppercased().hasSuffix(option) {
            text = String(text.dropLast(option.count))
            optioned = true
        }
        guard let to = text.range(of: " TO ", options: [.backwards, .caseInsensitive]) else { return nil }
        let grantee = text[to.upperBound...]
        // SQL Server takes back what was granted on with its grant option only with CASCADE.
        let cascade = optioned && grantee.hasPrefix("[") ? " CASCADE" : ""
        return "REVOKE " + text[text.index(text.startIndex, offsetBy: 6)..<to.lowerBound] + " FROM " + grantee + cascade
    }
}

extension SQLSession {
    /// The statements of this server's engine; MariaDB's roles differ from MySQL's.
    public func accessStatements() throws -> SQLAccessStatements {
        guard let engine else { throw SQLFailure("Not connected.") }
        switch engine {
        case .postgres: return SQLAccessStatements(.postgres)
        case .mysql: return SQLAccessStatements(version?.localizedCaseInsensitiveContains("mariadb") == true ? .mariadb : .mysql)
        case .clickhouse: return SQLAccessStatements(.clickhouse)
        case .mssql: return SQLAccessStatements(.sqlserver)
        case .redis: throw SQLFailure("Users and roles are read for PostgreSQL, MySQL, MariaDB, ClickHouse and SQL Server.")
        }
    }

    public func access() async throws -> SQLAccess {
        switch try accessStatements().dialect {
        case .postgres: try await postgresAccess()
        case .mysql: try await mysqlAccess(mariadb: false)
        case .mariadb: try await mysqlAccess(mariadb: true)
        case .clickhouse: try await clickHouseAccess()
        case .sqlserver: try await sqlServerAccess()
        }
    }

    /// What the account may do, as GRANT statements: SHOW GRANTS where the engine has it, PostgreSQL's ACLs of this database otherwise.
    public func grants(of account: SQLAccount) async throws -> [String] {
        let statements = try accessStatements()
        switch statements.dialect {
        case .postgres:
            return try await postgresGrants(of: account, statements)
        case .sqlserver:
            return try await sqlServerGrants(of: account, statements)
        default:
            // Roles granted show under Member Of; here only rights on something, without MySQL's USAGE, which every account has.
            return try await query("SHOW GRANTS FOR \(statements.account(account))", maxRows: 2000).rows.compactMap { $0.first ?? nil }
                .filter { $0.range(of: " ON ", options: .caseInsensitive) != nil && !$0.uppercased().hasPrefix("GRANT USAGE ON *.*") }
        }
    }

    /// Runs statements one after another, as the page asks for a change.
    public func change(_ statements: [String]) async throws {
        for statement in statements { _ = try await query(statement, maxRows: 0) }
    }

    // MARK: PostgreSQL

    private func postgresAccess() async throws -> SQLAccess {
        var access = SQLAccess()
        let roles = SQLRows(try await query("""
            SELECT rolname, rolsuper, rolinherit, rolcreaterole, rolcreatedb, rolcanlogin, rolreplication, rolbypassrls, rolconnlimit,
                   rolvaliduntil::text AS validuntil
            FROM pg_roles ORDER BY rolname
            """, maxRows: 10_000))
        let members = SQLRows(try await query("""
            SELECT m.rolname AS member, r.rolname AS role FROM pg_auth_members am
            JOIN pg_roles m ON m.oid = am.member JOIN pg_roles r ON r.oid = am.roleid ORDER BY r.rolname
            """, maxRows: 50_000))
        access.accounts = roles.rows.compactMap { row in
            guard let name = row["rolname"] else { return nil }
            var account = SQLAccount(name: name, kind: row["rolcanlogin"] == "true" ? .user : .role)
            account.builtin = name.hasPrefix("pg_")
            let flags: [(String, SQLAccount.Flag)] = [("rolcanlogin", .login), ("rolsuper", .superuser), ("rolcreatedb", .createdb), ("rolcreaterole", .createrole),
                                                      ("rolreplication", .replication), ("rolbypassrls", .bypassrls), ("rolinherit", .inherit)]
            account.flags = Set(flags.filter { row[$0.0] == "true" }.map(\.1))
            account.memberOf = members.rows.filter { $0["member"] == name }.compactMap { $0["role"] }
            if let limit = row["rolconnlimit"], limit != "-1" { account.facts.append((String(localized: "Connection limit"), limit)) }
            if let until = row["validuntil"], !until.isEmpty { account.facts.append((String(localized: "Password valid until"), until)) }
            return account
        }
        access.signedIn = try await query("SELECT current_user", maxRows: 1).rows.first?.first.flatMap { $0 } ?? ""
        return access
    }

    private func postgresGrants(of account: SQLAccount, _ statements: SQLAccessStatements) async throws -> [String] {
        let role = "(SELECT oid FROM pg_roles WHERE rolname = \(statements.literal(account.name)))"
        let rows = SQLRows(try await query("""
            SELECT 'DATABASE' AS kind, quote_ident(d.datname) AS name, a.privilege_type AS privilege, a.is_grantable AS grantable
              FROM pg_database d, aclexplode(d.datacl) a WHERE a.grantee = \(role) AND d.datname = current_database()
            UNION ALL
            SELECT 'SCHEMA', quote_ident(n.nspname), a.privilege_type, a.is_grantable
              FROM pg_namespace n, aclexplode(n.nspacl) a WHERE a.grantee = \(role) AND n.nspowner <> a.grantee
            UNION ALL
            SELECT CASE WHEN c.relkind = 'S' THEN 'SEQUENCE' ELSE 'TABLE' END, quote_ident(n.nspname) || '.' || quote_ident(c.relname),
                   a.privilege_type, a.is_grantable
              FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace, aclexplode(c.relacl) a
             WHERE a.grantee = \(role) AND c.relowner <> a.grantee AND n.nspname NOT IN ('pg_catalog', 'information_schema')
            ORDER BY 1, 2, 3
            """, maxRows: 20_000))
        // One statement per object and grant option, its privileges together, as SHOW GRANTS would write it.
        var grouped: [(key: String, privileges: [String])] = []
        for row in rows.rows {
            guard let kind = row["kind"], let name = row["name"], let privilege = row["privilege"] else { continue }
            let key = "\(kind) \(name)\(row["grantable"] == "true" ? "\u{1}" : "")"
            if let index = grouped.firstIndex(where: { $0.key == key }) { grouped[index].privileges.append(privilege) } else { grouped.append((key, [privilege])) }
        }
        return grouped.map { group in
            let grantable = group.key.hasSuffix("\u{1}")
            let on = grantable ? String(group.key.dropLast()) : group.key
            return "GRANT \(group.privileges.joined(separator: ", ")) ON \(on) TO \(statements.identifier(account.name))" + (grantable ? " WITH GRANT OPTION" : "")
        }
    }

    // MARK: MySQL, MariaDB

    private func mysqlAccess(mariadb: Bool) async throws -> SQLAccess {
        var access = SQLAccess()
        let users = SQLRows(try await query("SELECT * FROM mysql.user ORDER BY User, Host", maxRows: 10_000))
        // Who has which role: MySQL's role_edges, MariaDB's roles_mapping.
        var edges: [(to: String, role: String)] = []
        if mariadb {
            for row in SQLRows(try await query("SELECT User, Host, Role FROM mysql.roles_mapping", maxRows: 50_000)).rows {
                guard let user = row["user"], let role = row["role"] else { continue }
                let host = row["host"] ?? ""
                edges.append((host.isEmpty ? user : "\(user)@\(host)", role))
            }
        } else {
            for row in SQLRows(try await query("SELECT FROM_USER, FROM_HOST, TO_USER, TO_HOST FROM mysql.role_edges", maxRows: 50_000)).rows {
                guard let from = row["from_user"], let to = row["to_user"] else { continue }
                edges.append(("\(to)@\(row["to_host"] ?? "%")", "\(from)@\(row["from_host"] ?? "%")"))
            }
        }
        let roleIDs = Set(edges.map(\.role))
        // MariaDB keeps the lock in global_priv's JSON, not in mysql.user.
        var lockedOnes: Set<String> = []
        if mariadb, let rows = try? await query("SELECT User, Host FROM mysql.global_priv WHERE JSON_VALUE(Priv, '$.account_locked') IN ('true', '1')", maxRows: 10_000) {
            lockedOnes = Set(SQLRows(rows).rows.compactMap { row in row["user"].map { "\($0)@\(row["host"] ?? "")" } })
        }
        access.accounts = users.rows.compactMap { row in
            guard let name = row["user"] else { return nil }
            let host = row["host"] ?? ""
            let isRole = mariadb ? row["is_role"] == "Y"
                                 : roleIDs.contains("\(name)@\(host)") || (row["account_locked"] == "Y" && (row["authentication_string"] ?? "").isEmpty)
            var account = SQLAccount(name: name, host: mariadb && isRole ? nil : host, kind: isRole ? .role : .user)
            account.builtin = name.hasPrefix("mysql.") || name.hasPrefix("mariadb.") || (mariadb && name == "PUBLIC")
            account.locked = row["account_locked"] == "Y" || lockedOnes.contains("\(name)@\(host)")
            account.memberOf = edges.filter { $0.to == account.id }.map(\.role)
            if !isRole {
                if let plugin = row["plugin"], !plugin.isEmpty { account.facts.append((String(localized: "Signs in with"), plugin)) }
                if row["password_expired"] == "Y" { account.facts.append((String(localized: "Password"), String(localized: "expired"))) }
                if let lifetime = row["password_lifetime"], !lifetime.isEmpty, lifetime != "0" {
                    account.facts.append((String(localized: "Password lifetime"), String(localized: "\(lifetime) days")))
                }
                if let limit = row["max_user_connections"], limit != "0", !limit.isEmpty { account.facts.append((String(localized: "Connection limit"), limit)) }
            }
            return account
        }
        // CURRENT_USER() is user@host as the server matched it.
        if let current = try await query("SELECT CURRENT_USER()", maxRows: 1).rows.first?.first ?? nil {
            access.signedIn = current
        }
        return access
    }

    // MARK: ClickHouse

    private func clickHouseAccess() async throws -> SQLAccess {
        var access = SQLAccess()
        let users = SQLRows(try await query("""
            SELECT name, storage, toString(auth_type) AS auth, toString(host_ip) AS ips, toString(host_names) AS names,
                   default_roles_all, toString(default_roles_list) AS defaults, default_database
            FROM system.users ORDER BY name
            """, maxRows: 10_000))
        let roles = SQLRows(try await query("SELECT name, storage FROM system.roles ORDER BY name", maxRows: 10_000))
        let grants = SQLRows(try await query("SELECT user_name, role_name, granted_role_name FROM system.role_grants", maxRows: 50_000))
        func memberOf(_ name: String, user: Bool) -> [String] {
            grants.rows.filter { (user ? $0["user_name"] : $0["role_name"]) == name }.compactMap { $0["granted_role_name"] }
        }
        func list(_ text: String?) -> String {
            let inner = (text ?? "").trimmingCharacters(in: CharacterSet(charactersIn: "[]")).replacingOccurrences(of: "'", with: "")
            return inner.isEmpty ? "—" : inner.replacingOccurrences(of: ",", with: ", ")
        }
        for row in users.rows {
            guard let name = row["name"] else { continue }
            var account = SQLAccount(name: name, kind: .user)
            account.memberOf = memberOf(name, user: true)
            account.editable = row["storage"] != "users_xml"
            account.facts.append((String(localized: "Signs in with"), list(row["auth"])))
            let hosts = [list(row["ips"]), list(row["names"])].filter { $0 != "—" }
            account.facts.append((String(localized: "From"), hosts.isEmpty ? "—" : hosts.joined(separator: ", ").replacingOccurrences(of: "::/0", with: String(localized: "anywhere"))))
            if row["default_roles_all"] != "1" { account.facts.append((String(localized: "Default roles"), list(row["defaults"]))) }
            if let database = row["default_database"], !database.isEmpty { account.facts.append((String(localized: "Default database"), database)) }
            account.facts.append((String(localized: "Defined in"), Self.storage(row["storage"])))
            access.accounts.append(account)
        }
        for row in roles.rows {
            guard let name = row["name"] else { continue }
            var account = SQLAccount(name: name, kind: .role)
            account.memberOf = memberOf(name, user: false)
            account.editable = row["storage"] != "users_xml"
            account.facts.append((String(localized: "Defined in"), Self.storage(row["storage"])))
            access.accounts.append(account)
        }
        access.signedIn = try await query("SELECT currentUser()", maxRows: 1).rows.first?.first.flatMap { $0 } ?? ""
        return access
    }

    // MARK: SQL Server

    /// Logins and server roles, and the users and roles of the connection's database; a login's user there joins it.
    private func sqlServerAccess() async throws -> SQLAccess {
        var access = SQLAccess()
        let database = try await query("SELECT DB_NAME()", maxRows: 1).rows.first?.first.flatMap { $0 } ?? ""
        let server = SQLRows(try await query("""
            SELECT p.name, p.type, CAST(p.is_disabled AS int) AS disabled, CAST(p.is_fixed_role AS int) AS fixed,
                   p.default_database_name AS defaultdb, CAST(l.is_policy_checked AS int) AS policy,
                   CAST(l.is_expiration_checked AS int) AS expiration, CONVERT(varchar(19), p.create_date, 120) AS created
            FROM sys.server_principals p LEFT JOIN sys.sql_logins l ON l.principal_id = p.principal_id
            WHERE p.type IN ('S', 'U', 'G', 'E', 'X', 'R') ORDER BY p.name
            """, maxRows: 10_000))
        let serverMembers = SQLRows(try await query("""
            SELECT r.name AS role, m.name AS member FROM sys.server_role_members rm
            JOIN sys.server_principals r ON r.principal_id = rm.role_principal_id
            JOIN sys.server_principals m ON m.principal_id = rm.member_principal_id
            """, maxRows: 50_000))
        let local = SQLRows(try await query("""
            SELECT dp.name, dp.type, CAST(dp.is_fixed_role AS int) AS fixed, dp.default_schema_name AS schemaname,
                   dp.authentication_type_desc AS auth, sp.name AS login
            FROM sys.database_principals dp LEFT JOIN sys.server_principals sp ON sp.sid = dp.sid AND dp.type <> 'R'
            WHERE dp.type IN ('S', 'U', 'G', 'E', 'X', 'R') ORDER BY dp.name
            """, maxRows: 10_000))
        let localMembers = SQLRows(try await query("""
            SELECT r.name AS role, m.name AS member FROM sys.database_role_members rm
            JOIN sys.database_principals r ON r.principal_id = rm.role_principal_id
            JOIN sys.database_principals m ON m.principal_id = rm.member_principal_id
            """, maxRows: 50_000))
        func localRoles(of member: String) -> [String] {
            localMembers.rows.filter { $0["member"] == member }.compactMap { $0["role"].map { "\(database).\($0)" } }
        }
        let userOfLogin = Dictionary(local.rows.compactMap { row in row["login"].flatMap { login in row["name"].map { (login, $0) } } },
                                     uniquingKeysWith: { first, _ in first })
        let types = ["S": String(localized: "SQL Server login"), "U": String(localized: "Windows login"), "G": String(localized: "Windows group"),
                     "E": String(localized: "Microsoft Entra login"), "X": String(localized: "Microsoft Entra group")]
        for row in server.rows {
            guard let name = row["name"], let type = row["type"] else { continue }
            if type == "R" {
                var role = SQLAccount(name: name, kind: .role)
                role.builtin = row["fixed"] == "1" || name == "public"
                role.memberOf = serverMembers.rows.filter { $0["member"] == name }.compactMap { $0["role"] }
                role.facts.append((String(localized: "Applies to"), String(localized: "the whole server")))
                access.accounts.append(role)
                continue
            }
            var login = SQLAccount(name: name, kind: .user)
            login.builtin = name.hasPrefix("##") || name.hasPrefix("NT ")
            login.locked = row["disabled"] == "1"
            login.hasPassword = type == "S"
            login.databaseUser = userOfLogin[name]
            login.memberOf = serverMembers.rows.filter { $0["member"] == name }.compactMap { $0["role"] }
                + (login.databaseUser.map(localRoles) ?? [])
            login.facts.append((String(localized: "Signs in with"), types[type] ?? type))
            login.facts.append((String(localized: "User in \(database)"), login.databaseUser ?? String(localized: "none: it can't use this database")))
            if let defaultDatabase = row["defaultdb"] { login.facts.append((String(localized: "Default database"), defaultDatabase)) }
            if type == "S" {
                login.facts.append((String(localized: "Password policy"), row["policy"] == "1" ? String(localized: "checked") : String(localized: "off")))
                if row["expiration"] == "1" { login.facts.append((String(localized: "Password"), String(localized: "expires"))) }
            }
            if let created = row["created"] { login.facts.append((String(localized: "Created"), created)) }
            access.accounts.append(login)
        }
        for row in local.rows where row["login"] == nil {
            guard let name = row["name"], let type = row["type"] else { continue }
            var account = SQLAccount(name: name, kind: type == "R" ? .role : .user)
            account.database = database
            account.memberOf = localRoles(of: name)
            if type == "R" {
                account.builtin = row["fixed"] == "1" || name == "public"
                account.facts.append((String(localized: "Applies to"), String(localized: "the database \(database)")))
            } else {
                account.builtin = ["dbo", "guest", "sys", "INFORMATION_SCHEMA"].contains(name)
                account.hasPassword = row["auth"] == "DATABASE"
                account.facts.append((String(localized: "Signs in with"), row["auth"] == "DATABASE" ? String(localized: "its own password (contained user)")
                                                                                       : String(localized: "nothing: a user without a login")))
                if let schema = row["schemaname"] { account.facts.append((String(localized: "Default schema"), schema)) }
            }
            access.accounts.append(account)
        }
        access.signedIn = try await query("SELECT SUSER_SNAME()", maxRows: 1).rows.first?.first.flatMap { $0 } ?? ""
        return access
    }

    /// The rights of the account's principal in this database, and a login's on the server, as GRANT (or DENY) statements.
    private func sqlServerGrants(of account: SQLAccount, _ statements: SQLAccessStatements) async throws -> [String] {
        var grants: [String] = []
        if account.database == nil {
            // CONNECT SQL every login has, as MySQL's USAGE.
            let rows = SQLRows(try await query("""
                SELECT sp.state_desc AS state, sp.permission_name AS permission, sp.class_desc AS class,
                       COALESCE(e.name, '') AS endpoint
                FROM sys.server_permissions sp JOIN sys.server_principals p ON p.principal_id = sp.grantee_principal_id
                LEFT JOIN sys.endpoints e ON sp.class = 105 AND e.endpoint_id = sp.major_id
                WHERE p.name = \(statements.literal(account.name)) AND sp.permission_name <> 'CONNECT SQL'
                ORDER BY sp.permission_name
                """, maxRows: 5_000))
            for row in rows.rows {
                guard let state = row["state"], let permission = row["permission"] else { continue }
                let on = row["class"] == "ENDPOINT" ? " ON ENDPOINT::" + statements.identifier(row["endpoint"] ?? "") : ""
                grants.append(Self.statement(state, permission, on, statements.identifier(account.name)))
            }
        }
        guard let principal = account.database != nil ? account.name : account.databaseUser else { return grants }
        let rows = SQLRows(try await query("""
            SELECT dp.state_desc AS state, dp.permission_name AS permission, dp.class_desc AS class,
                   QUOTENAME(OBJECT_SCHEMA_NAME(dp.major_id)) + '.' + QUOTENAME(OBJECT_NAME(dp.major_id)) AS object,
                   QUOTENAME(SCHEMA_NAME(dp.major_id)) AS schemaname
            FROM sys.database_permissions dp JOIN sys.database_principals p ON p.principal_id = dp.grantee_principal_id
            WHERE p.name = \(statements.literal(principal)) AND NOT (dp.class = 0 AND dp.permission_name = 'CONNECT')
                  AND dp.class IN (0, 1, 3) AND dp.minor_id = 0
            ORDER BY dp.class, 4, 5, dp.permission_name
            """, maxRows: 20_000))
        // One statement per object and state, its permissions together.
        var grouped: [(key: String, state: String, on: String, permissions: [String])] = []
        for row in rows.rows {
            guard let state = row["state"], let permission = row["permission"] else { continue }
            let on: String = switch row["class"] {
            case "OBJECT_OR_COLUMN": " ON OBJECT::" + (row["object"] ?? "")
            case "SCHEMA": " ON SCHEMA::" + (row["schemaname"] ?? "")
            default: ""
            }
            let key = state + on
            if let index = grouped.firstIndex(where: { $0.key == key }) { grouped[index].permissions.append(permission) }
            else { grouped.append((key, state, on, [permission])) }
        }
        grants += grouped.map { Self.statement($0.state, $0.permissions.joined(separator: ", "), $0.on, statements.identifier(principal)) }
        return grants
    }

    /// GRANT, GRANT … WITH GRANT OPTION or DENY, as sys.*_permissions' state_desc says.
    private static func statement(_ state: String, _ permissions: String, _ on: String, _ grantee: String) -> String {
        switch state {
        case "DENY": "DENY \(permissions)\(on) TO \(grantee)"
        case "GRANT_WITH_GRANT_OPTION": "GRANT \(permissions)\(on) TO \(grantee) WITH GRANT OPTION"
        default: "GRANT \(permissions)\(on) TO \(grantee)"
        }
    }

    private static func storage(_ storage: String?) -> String {
        switch storage {
        case "users_xml": String(localized: "the server's configuration (users.xml)")
        case "local_directory": String(localized: "SQL (access storage on disk)")
        case "replicated": String(localized: "SQL, replicated over the cluster")
        default: storage ?? "—"
        }
    }
}
