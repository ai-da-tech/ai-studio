import Foundation

// Users and roles of the SQL databases: PostgreSQL's roles (a user being a role that signs in), MySQL's and MariaDB's
// accounts and roles, ClickHouse's users and roles — read into one shape, changed with each engine's own statements.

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

    public var id: String { host.map { "\(name)@\($0)" } ?? name }

    public init(name: String, host: String? = nil, kind: Kind) {
        self.name = name
        self.host = host
        self.kind = kind
    }

    public static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.id == rhs.id && lhs.kind == rhs.kind && lhs.builtin == rhs.builtin && lhs.locked == rhs.locked && lhs.flags == rhs.flags
            && lhs.memberOf == rhs.memberOf && lhs.editable == rhs.editable && lhs.facts.map { $0.0 + "\u{1}" + $0.1 } == rhs.facts.map { $0.0 + "\u{1}" + $0.1 }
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
    public enum Dialect: Sendable { case postgres, mysql, mariadb, clickhouse }

    public let dialect: Dialect

    public init(_ dialect: Dialect) { self.dialect = dialect }

    /// What a grant may be on, as the engine names it.
    public enum Target: String, Sendable, CaseIterable, Identifiable {
        case table, schemaTables, schema, database, everything
        public var id: String { rawValue }
    }

    public var targets: [Target] {
        dialect == .postgres ? [.table, .schemaTables, .schema, .database] : [.table, .database, .everything]
    }

    /// The privileges usually granted on a target; others may be typed.
    public func privileges(on target: Target) -> [String] {
        switch (dialect, target) {
        case (.postgres, .table), (.postgres, .schemaTables): ["SELECT", "INSERT", "UPDATE", "DELETE", "TRUNCATE", "REFERENCES", "TRIGGER"]
        case (.postgres, .schema): ["USAGE", "CREATE"]
        case (.postgres, _): ["CONNECT", "CREATE", "TEMPORARY"]
        case (.clickhouse, _): ["SELECT", "INSERT", "ALTER", "CREATE", "DROP", "TRUNCATE", "OPTIMIZE", "SHOW"]
        case (_, .table): ["SELECT", "INSERT", "UPDATE", "DELETE", "CREATE", "DROP", "ALTER", "INDEX", "TRIGGER", "REFERENCES"]
        default: ["SELECT", "INSERT", "UPDATE", "DELETE", "CREATE", "DROP", "ALTER", "INDEX", "EXECUTE", "CREATE VIEW", "SHOW VIEW", "TRIGGER", "EVENT"]
        }
    }

    /// An example of the target's name, for the field.
    public func example(of target: Target) -> String {
        switch target {
        case .table: dialect == .postgres ? "public.orders" : "shop.orders"
        case .schemaTables, .schema: "public"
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
                if character == (open == "`" ? "`" : "\"") { quote = nil }
            } else if character == "\"" || character == "`" {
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
            if part == "*" || part.hasPrefix("\"") || part.hasPrefix("`") { return part }
            return identifier(part)
        }.joined(separator: ".")
    }

    /// Text as a string literal; MySQL and ClickHouse read backslashes as escapes, PostgreSQL doesn't.
    public func literal(_ text: String) -> String {
        var text = text
        if dialect != .postgres { text = text.replacingOccurrences(of: "\\", with: "\\\\") }
        return "'" + text.replacingOccurrences(of: "'", with: "''") + "'"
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
        }
    }

    public func createRole(_ name: String) -> String {
        switch dialect {
        case .postgres: "CREATE ROLE \(identifier(name)) NOLOGIN"
        case .mysql, .mariadb: "CREATE ROLE \(literal(name))"
        case .clickhouse: "CREATE ROLE \(identifier(name))"
        }
    }

    public func drop(_ account: SQLAccount) -> String {
        let what = dialect == .postgres || account.kind == .role ? "ROLE" : "USER"
        return "DROP \(what) \(self.account(account))"
    }

    public func password(of account: SQLAccount, _ password: String) -> String {
        switch dialect {
        case .postgres: "ALTER ROLE \(self.account(account)) PASSWORD \(literal(password))"
        case .mysql, .mariadb: "ALTER USER \(self.account(account)) IDENTIFIED BY \(literal(password))"
        case .clickhouse: "ALTER USER \(self.account(account)) IDENTIFIED WITH sha256_password BY \(literal(password))"
        }
    }

    /// PostgreSQL's attribute on or off: `ALTER ROLE x NOSUPERUSER`.
    public func set(_ flag: SQLAccount.Flag, _ on: Bool, of account: SQLAccount) -> String {
        "ALTER ROLE \(self.account(account)) \(on ? "" : "NO")\(flag.keyword)"
    }

    /// MySQL's account lock.
    public func lock(_ account: SQLAccount, _ locked: Bool) -> String {
        "ALTER USER \(self.account(account)) ACCOUNT \(locked ? "LOCK" : "UNLOCK")"
    }

    public func grant(_ role: SQLAccount, to account: SQLAccount) -> String {
        "GRANT \(self.account(role)) TO \(self.account(account))"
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
        "REVOKE \(self.account(role)) FROM \(self.account(account))"
    }

    /// Privileges on a target: `GRANT SELECT, INSERT ON TABLE public.orders TO x`.
    public func grant(_ privileges: [String], on target: Target, _ name: String, to account: SQLAccount, grantable: Bool) -> String {
        let on: String = switch (dialect, target) {
        case (.postgres, .table): "TABLE " + object(name)
        case (.postgres, .schemaTables): "ALL TABLES IN SCHEMA " + object(name)
        case (.postgres, .schema): "SCHEMA " + object(name)
        case (.postgres, _): "DATABASE " + object(name)
        case (_, .everything): "*.*"
        case (_, .database): object(name) + ".*"
        default: object(name)
        }
        return "GRANT \(privileges.joined(separator: ", ")) ON \(on) TO \(self.account(account))" + (grantable ? " WITH GRANT OPTION" : "")
    }

    /// What undoes a grant as SHOW GRANTS writes it; nil for what can't be revoked (MySQL's USAGE) or isn't a grant.
    public static func revoking(_ grant: String) -> String? {
        var text = grant.trimmingCharacters(in: .whitespacesAndNewlines)
        guard text.uppercased().hasPrefix("GRANT ") else { return nil }
        if text.uppercased().hasPrefix("GRANT USAGE ON *.*") { return nil }
        for option in [" WITH GRANT OPTION", " WITH ADMIN OPTION"] where text.uppercased().hasSuffix(option) {
            text = String(text.dropLast(option.count))
        }
        guard let to = text.range(of: " TO ", options: [.backwards, .caseInsensitive]) else { return nil }
        return "REVOKE " + text[text.index(text.startIndex, offsetBy: 6)..<to.lowerBound] + " FROM " + text[to.upperBound...]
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
        case .mssql, .redis: throw SQLFailure("Users and roles are read for PostgreSQL, MySQL, MariaDB and ClickHouse.")
        }
    }

    public func access() async throws -> SQLAccess {
        switch try accessStatements().dialect {
        case .postgres: try await postgresAccess()
        case .mysql: try await mysqlAccess(mariadb: false)
        case .mariadb: try await mysqlAccess(mariadb: true)
        case .clickhouse: try await clickHouseAccess()
        }
    }

    /// What the account may do, as GRANT statements: SHOW GRANTS where the engine has it, PostgreSQL's ACLs of this database otherwise.
    public func grants(of account: SQLAccount) async throws -> [String] {
        let statements = try accessStatements()
        switch statements.dialect {
        case .postgres:
            return try await postgresGrants(of: account, statements)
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

    private static func storage(_ storage: String?) -> String {
        switch storage {
        case "users_xml": String(localized: "the server's configuration (users.xml)")
        case "local_directory": String(localized: "SQL (access storage on disk)")
        case "replicated": String(localized: "SQL, replicated over the cluster")
        default: storage ?? "—"
        }
    }
}
