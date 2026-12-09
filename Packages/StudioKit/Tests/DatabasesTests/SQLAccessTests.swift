import Foundation
import Testing
@testable import Databases

@Suite struct SQLAccessTests {
    @Test func statementsQuoteAsEachEngineDoes() {
        let postgres = SQLAccessStatements(.postgres)
        #expect(postgres.identifier("reader") == "reader")
        #expect(postgres.identifier("Reader") == "\"Reader\"")
        #expect(postgres.identifier("user") == "\"user\"")
        #expect(postgres.identifier("a\"b") == "\"a\"\"b\"")
        #expect(postgres.object("public.Orders") == "public.\"Orders\"")
        #expect(postgres.object("\"My Schema\".orders") == "\"My Schema\".orders")
        #expect(postgres.literal("it's\\") == "'it''s\\'")
        #expect(postgres.createUser("app", host: nil, password: "pw", flags: [.createdb]) == "CREATE ROLE app WITH CREATEDB LOGIN PASSWORD 'pw'")
        let app = SQLAccount(name: "app", kind: .user)
        #expect(postgres.set(.superuser, false, of: app) == "ALTER ROLE app NOSUPERUSER")
        #expect(postgres.grant(["SELECT", "INSERT"], on: .schemaTables, "public", to: app, grantable: true)
                == "GRANT SELECT, INSERT ON ALL TABLES IN SCHEMA public TO app WITH GRANT OPTION")
        #expect(postgres.drop(app) == "DROP ROLE app")

        let mysql = SQLAccessStatements(.mysql)
        let user = SQLAccount(name: "o'brien", host: "%", kind: .user)
        #expect(mysql.account(user) == "'o''brien'@'%'")
        #expect(mysql.literal("a\\b") == "'a\\\\b'")
        #expect(mysql.createUser("app", host: "10.0.%", password: "pw") == "CREATE USER 'app'@'10.0.%' IDENTIFIED BY 'pw'")
        #expect(mysql.grant(["SELECT"], on: .database, "shop", to: user, grantable: false) == "GRANT SELECT ON `shop`.* TO 'o''brien'@'%'")
        #expect(mysql.grant(["ALL PRIVILEGES"], on: .everything, "", to: user, grantable: false) == "GRANT ALL PRIVILEGES ON *.* TO 'o''brien'@'%'")
        #expect(mysql.lock(user, true) == "ALTER USER 'o''brien'@'%' ACCOUNT LOCK")
        #expect(mysql.drop(SQLAccount(name: "r", host: "%", kind: .role)) == "DROP ROLE 'r'@'%'")
        let mariadbRole = SQLAccount(name: "readers", kind: .role)
        #expect(SQLAccessStatements(.mariadb).grant(mariadbRole, to: user) == "GRANT 'readers' TO 'o''brien'@'%'")

        let clickhouse = SQLAccessStatements(.clickhouse)
        #expect(clickhouse.password(of: app, "x") == "ALTER USER `app` IDENTIFIED WITH sha256_password BY 'x'")
        #expect(clickhouse.grant(["SELECT"], on: .table, "shop.orders", to: app, grantable: false) == "GRANT SELECT ON `shop`.`orders` TO `app`")

        let sqlserver = SQLAccessStatements(.sqlserver)
        #expect(sqlserver.identifier("a]b") == "[a]]b]")
        #expect(sqlserver.literal("it's\\") == "N'it''s\\'")
        #expect(sqlserver.object("dbo.[My Table]") == "[dbo].[My Table]")
        #expect(sqlserver.createUser("app", host: nil, password: "pw") == "CREATE LOGIN [app] WITH PASSWORD = N'pw'; CREATE USER [app] FOR LOGIN [app]")
        var login = SQLAccount(name: "app", kind: .user)
        let serverRole = SQLAccount(name: "sysadmin", kind: .role)
        var databaseRole = SQLAccount(name: "readers", kind: .role)
        databaseRole.database = "shop"
        #expect(databaseRole.id == "shop.readers")
        // A login without a user in the database gets one before its rights there.
        #expect(sqlserver.grant(databaseRole, to: login) == "CREATE USER [app] FOR LOGIN [app]; ALTER ROLE [readers] ADD MEMBER [app]")
        login.databaseUser = "app_user"
        #expect(sqlserver.grant(databaseRole, to: login) == "ALTER ROLE [readers] ADD MEMBER [app_user]")
        #expect(sqlserver.grant(serverRole, to: login) == "ALTER SERVER ROLE [sysadmin] ADD MEMBER [app]")
        #expect(sqlserver.revoke(databaseRole, from: login) == "ALTER ROLE [readers] DROP MEMBER [app_user]")
        #expect(sqlserver.grant(["SELECT"], on: .table, "dbo.orders", to: login, grantable: false) == "GRANT SELECT ON OBJECT::[dbo].[orders] TO [app_user]")
        #expect(sqlserver.grant(["CREATE TABLE"], on: .database, "shop", to: login, grantable: false) == "GRANT CREATE TABLE TO [app_user]")
        #expect(sqlserver.lock(login, true) == "ALTER LOGIN [app] DISABLE")
        #expect(sqlserver.drop(login) == "DROP USER [app_user]; DROP LOGIN [app]")
        #expect(sqlserver.drop(databaseRole) == "DROP ROLE [readers]")
        #expect(sqlserver.drop(serverRole) == "DROP SERVER ROLE [sysadmin]")
        #expect(!sqlserver.canGrant(serverRole, to: databaseRole) && sqlserver.canGrant(databaseRole, to: login))
    }

    @Test func grantsAreRevokedAsWritten() {
        #expect(SQLAccessStatements.revoking("GRANT SELECT, INSERT ON `shop`.* TO `app`@`%` WITH GRANT OPTION") == "REVOKE SELECT, INSERT ON `shop`.* FROM `app`@`%`")
        #expect(SQLAccessStatements.revoking("GRANT USAGE ON *.* TO `app`@`%`") == nil)
        #expect(SQLAccessStatements.revoking("GRANT SELECT ON shop.* TO app") == "REVOKE SELECT ON shop.* FROM app")
        #expect(SQLAccessStatements.revoking("REVOKE INSERT ON shop.orders FROM app") == nil)
        #expect(SQLAccessStatements.revoking("GRANT SELECT ON TABLE public.\"TO x\" TO app") == "REVOKE SELECT ON TABLE public.\"TO x\" FROM app")
        #expect(SQLAccessStatements.revoking("GRANT SELECT ON OBJECT::[dbo].[t] TO [app] WITH GRANT OPTION") == "REVOKE SELECT ON OBJECT::[dbo].[t] FROM [app] CASCADE")
        #expect(SQLAccessStatements.revoking("DENY SELECT ON OBJECT::[dbo].[t] TO [app]") == nil)
    }
}

/// Users, roles and grants made, read and dropped on each test server: `STUDIO_ACCESS_LIVE=1` with the test databases up
/// (scripts/test-databases), or `=mssql,postgres` for some. MySQL and MariaDB as root, SQL Server as sa, who may make users.
@Test(.enabled(if: ProcessInfo.processInfo.environment["STUDIO_ACCESS_LIVE"] != nil))
func accessIsManagedOnEveryTestServer() async throws {
    let servers: [SQLConnection] = [
        SQLConnection(engine: .postgres, host: "127.0.0.1", port: 15432, database: "shop", user: "studio", password: "studio"),
        SQLConnection(engine: .mysql, host: "127.0.0.1", port: 13306, user: "root", password: "studio"),
        SQLConnection(engine: .mysql, host: "127.0.0.1", port: 13307, user: "root", password: "studio"),
        SQLConnection(engine: .clickhouse, host: "127.0.0.1", port: 18123, user: "studio", password: "studio", ssl: false),
        SQLConnection(engine: .mssql, host: "127.0.0.1", port: 11433, database: "shop", user: "sa", password: "Studio-Pass-1"),
    ]
    // `STUDIO_ACCESS_LIVE=mssql,postgres` tries only those engines.
    let only = Set((ProcessInfo.processInfo.environment["STUDIO_ACCESS_LIVE"] ?? "").split(separator: ",").map(String.init))
    for server in servers where only == ["1"] || only.contains(server.engine.rawValue) {
        let session = SQLSession()
        try await session.connect(server)
        let statements = try await session.accessStatements()
        let suffix = UUID().uuidString.prefix(6).lowercased()
        let (userName, roleName) = ("ai_studio_user_\(suffix)", "ai_studio_role_\(suffix)")
        var access = try await session.access()
        #expect(!access.signedIn.isEmpty)
        #expect(access.account(access.signedIn) != nil, "\(server.port ?? 0): \(access.signedIn) among \(access.accounts.map(\.id))")

        // SQL Server checks a login's password against its policy.
        let password = statements.dialect == .sqlserver ? "Pw'1\\x-Strong-42" : "pw'1\\x"
        try await session.change([statements.createUser(userName, host: "%", password: password), statements.createRole(roleName)])
        access = try await session.access()
        let user = try #require(access.users.first { $0.name == userName })
        let role = try #require(access.roles.first { $0.name == roleName })
        let (target, name): (SQLAccessStatements.Target, String) = switch statements.dialect {
        case .postgres: (.schema, "public")
        case .sqlserver: (.schema, "dbo")
        default: (.database, "shop")
        }
        let privilege = statements.dialect == .postgres ? "USAGE" : "SELECT"
        try await session.change([statements.grant(role, to: user), statements.grant([privilege], on: target, name, to: role, grantable: false),
                                  statements.password(of: user, statements.dialect == .sqlserver ? "Other-Strong-Pass-7" : "other")])
        access = try await session.access()
        #expect(access.account(user.id)?.memberOf == [role.id])
        #expect(access.members(of: role).map(\.id).contains(user.id), "\(server.port ?? 0): \(access.members(of: role).map(\.id))")
        let grants = try await session.grants(of: role)
        let granted = try #require(grants.first { $0.contains(privilege) }, "\(grants)")
        try await session.change([try #require(SQLAccessStatements.revoking(granted))])
        #expect(try await session.grants(of: role).first { $0.contains(privilege) } == nil)
        switch statements.dialect {
        case .postgres:
            try await session.change([statements.set(.createdb, true, of: user)])
            #expect(try await session.access().account(user.id)?.flags.contains(.createdb) == true)
        case .mysql, .mariadb, .sqlserver:
            try await session.change([statements.lock(user, true)])
            let locked = try await session.access().account(user.id)
            #expect(locked?.locked == true, "\(server.port ?? 0): \(String(describing: locked))")
        case .clickhouse:
            break
        }
        try await session.change([statements.revoke(role, from: user)])
        #expect(try await session.access().account(user.id)?.memberOf == [])
        try await session.change([statements.drop(user), statements.drop(role)])
        access = try await session.access()
        #expect(access.account(user.id) == nil && access.account(role.id) == nil)
        await session.close()
    }
}
