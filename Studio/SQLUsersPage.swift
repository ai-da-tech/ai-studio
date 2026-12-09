import AppKit
import Databases
import StudioArt
import SwiftUI

/// A SQL database's users and roles, as the Mongo page has them: PostgreSQL's roles (a user being a role that signs in)
/// with their attributes, MySQL's and MariaDB's accounts and roles, ClickHouse's users and roles; for each what it is a
/// member of and what it may do, as GRANT statements; SQL Server's logins and server roles with the users and roles of the
/// connection's database. Changes only where the connection isn't read-only.
@MainActor
@Observable
final class SQLUsersState {
    enum Part: String { case users, roles }

    var part = Part.users
    var filter = ""
    var showsBuiltin = false
    var pickedUser: SQLAccount.ID?
    var pickedRole: SQLAccount.ID?
    private(set) var access: SQLAccess?
    private(set) var statements: SQLAccessStatements?
    private(set) var error: String?
    private(set) var isLoading = false
    /// Counts the reads, so an account's grants are read again after a change.
    private(set) var loads = 0
    var problem: String?

    func load(_ session: SQLSession) async {
        isLoading = true
        defer { isLoading = false }
        do {
            statements = try await session.accessStatements()
            access = try await session.access()
            loads += 1
            error = nil
        } catch is CancellationError {
        } catch {
            self.error = error.localizedDescription
        }
    }

    /// Statements run one after another; a failure shows in an alert, and everything is read again.
    func change(_ session: SQLSession, _ statements: [String]) {
        Task {
            do {
                try await session.change(statements)
            } catch {
                problem = error.localizedDescription
            }
            await load(session)
        }
    }

    private func shown(_ accounts: [SQLAccount]) -> [SQLAccount] {
        let filter = filter.trimmingCharacters(in: .whitespaces).lowercased()
        return accounts.filter { (showsBuiltin || !$0.builtin) && (filter.isEmpty || $0.id.lowercased().contains(filter)) }
    }

    var shownUsers: [SQLAccount] { shown(access?.users ?? []) }
    var shownRoles: [SQLAccount] { shown(access?.roles ?? []) }
    var builtinCount: Int { (access?.accounts ?? []).filter(\.builtin).count }
    var hasHosts: Bool { statements?.dialect == .mysql || statements?.dialect == .mariadb }
}

extension SQLAccount {
    /// The PostgreSQL attributes it has, briefly, for the table.
    var flagSummary: String {
        let names: [(Flag, String)] = [(.superuser, String(localized: "superuser")), (.createdb, String(localized: "creates databases")),
                                       (.createrole, String(localized: "creates roles")), (.replication, String(localized: "replication")),
                                       (.bypassrls, String(localized: "bypasses row security"))]
        return names.filter { flags.contains($0.0) }.map(\.1).joined(separator: ", ")
    }

    var kindOrder: Int { builtin ? 1 : 0 }
}

struct SQLUsersPage: View {
    let browser: SQLBrowser
    let session: SQLSession
    @State private var state = SQLUsersState()
    @State private var sheet: SQLUsersSheet.Kind?

    private var writes: Bool { !browser.entry.readOnly }

    var body: some View {
        VStack(spacing: 0) {
            bar
            Rectangle().fill(StudioColor.hairline).frame(height: 1)
            if let error = state.error, state.access == nil {
                ContentUnavailableView {
                    Label("The users can't be read", systemImage: "person.2.slash")
                } description: {
                    Text(verbatim: error)
                } actions: {
                    Button("Read Again") { Task { await state.load(session) } }
                }
            } else {
                let roles = state.part == .roles
                RememberedSplit(storageKey: roles ? "SQLRoleShare" : "SQLUserShare", minLeading: 380, minTrailing: 320, defaultFraction: 0.42,
                                hidesTrailing: picked == nil) {
                    VStack(spacing: 0) {
                        table
                        Rectangle().fill(StudioColor.hairline).frame(height: 1)
                        footer
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } trailing: {
                    if let picked, let access = state.access, let statements = state.statements {
                        SQLAccountView(account: picked, access: access, statements: statements, state: state, session: session,
                                       writes: writes && picked.editable && !picked.builtin, sheet: $sheet)
                            .id(picked.id)
                    } else {
                        Color.clear
                    }
                }
                .id(state.part)
            }
        }
        .task {
            await state.load(session)
            #if DEBUG
            // `-StudioSQLUsers roles` opens the roles, `user:id` or `role:id` picks one, `newUser` / `newRole` / `grant` opens the sheet.
            if let wanted = UserDefaults.standard.string(forKey: "StudioSQLUsers") {
                if wanted == "roles" { state.part = .roles }
                if wanted.hasPrefix("user:") { state.pickedUser = String(wanted.dropFirst(5)) }
                if wanted.hasPrefix("role:") { state.part = .roles; state.showsBuiltin = true; state.pickedRole = String(wanted.dropFirst(5)) }
                if wanted == "newUser" { sheet = .newUser }
                if wanted == "newRole" { state.part = .roles; sheet = .newRole }
                if wanted.hasPrefix("grant:"), let account = state.access?.account(String(wanted.dropFirst(6))) {
                    state.pickedUser = account.id
                    sheet = .grant(account)
                }
            }
            #endif
        }
        .alert("It didn't work", isPresented: Binding(get: { state.problem != nil }, set: { if !$0 { state.problem = nil } })) {
            Button("OK") { state.problem = nil }
        } message: {
            Text(verbatim: state.problem ?? "")
        }
        .sheet(item: $sheet) { kind in
            if let statements = state.statements {
                SQLUsersSheet(kind: kind, state: state, statements: statements, browser: browser, session: session) { sheet = nil }
            }
        }
    }

    private var picked: SQLAccount? {
        state.part == .users ? state.access?.account(state.pickedUser ?? "") : state.access?.account(state.pickedRole ?? "")
    }

    private var bar: some View {
        HStack(spacing: 8) {
            Picker("Show", selection: $state.part) {
                Text("Users").tag(SQLUsersState.Part.users)
                Text("Roles").tag(SQLUsersState.Part.roles)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .fixedSize()
            if let signedIn = state.access?.signedIn, !signedIn.isEmpty {
                Text("Signed in as \(signedIn)")
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            Spacer()
            if state.isLoading { ProgressView().controlSize(.mini) }
            if state.builtinCount > 0 {
                Toggle("Built-in", isOn: $state.showsBuiltin)
                    .toggleStyle(.checkbox)
                    .help(state.statements?.dialect == .postgres ? "PostgreSQL's own roles, such as pg_read_all_data and pg_monitor"
                                                                 : "The server's own accounts, such as mysql.sys")
            }
            TextField("Filter", text: $state.filter, prompt: Text("Filter"))
                .textFieldStyle(.roundedBorder)
                .frame(width: 160)
            Button { Task { await state.load(session) } } label: { Image(systemName: "arrow.clockwise") }
                .help("Read again")
                .accessibilityLabel("Read again")
            if writes {
                if state.part == .users {
                    Button("Create User…", systemImage: "plus") { sheet = .newUser }
                } else {
                    Button("Create Role…", systemImage: "plus") { sheet = .newRole }
                }
            } else {
                Label("Read only", systemImage: "lock")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .help("The project's database server is read-only, so this page changes nothing either.")
            }
        }
        .font(.system(size: 12))
        .buttonStyle(.borderless)
        .controlSize(.small)
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .disabled(state.statements == nil && state.error == nil)
    }

    @ViewBuilder private var table: some View {
        let users = state.part == .users
        let rows = users ? state.shownUsers : state.shownRoles
        Table(rows.sorted { ($0.kindOrder, $0.id.lowercased()) < ($1.kindOrder, $1.id.lowercased()) },
              selection: users ? $state.pickedUser : $state.pickedRole) {
            TableColumn(users ? "User" : "Role") { account in
                HStack(spacing: 4) {
                    Text(verbatim: account.name).lineLimit(1)
                    if account.id == state.access?.signedIn { Text("you").font(.caption2).foregroundStyle(.secondary) }
                    if account.locked { Image(systemName: "lock.fill").font(.caption2).foregroundStyle(.secondary).help("Locked: it can't sign in") }
                    if account.builtin { Text("built-in").font(.caption2).foregroundStyle(.tertiary) }
                }
            }
            .width(min: 100, ideal: 170)
            TableColumn("Host") { account in
                Text(verbatim: account.host.map { $0 == "%" ? String(localized: "any") : $0 } ?? "—").foregroundStyle(.secondary)
            }
            .width(min: state.hasHosts ? 50 : 0, ideal: state.hasHosts ? 90 : 0, max: state.hasHosts ? 200 : 0)
            TableColumn(users ? "Roles" : "Members") { account in
                let text = users ? account.memberOf.joined(separator: ", ") : (state.access?.members(of: account).map(\.name).joined(separator: ", ") ?? "")
                Text(verbatim: text.isEmpty ? "—" : text)
                    .foregroundStyle(text.isEmpty ? .tertiary : .primary)
                    .lineLimit(1)
                    .help(text)
            }
            .width(min: 100, ideal: 200)
            TableColumn("Attributes") { account in
                Text(verbatim: attributes(account)).foregroundStyle(.secondary).lineLimit(1)
            }
            .width(min: 80, ideal: 160)
        }
        .contextMenu(forSelectionType: SQLAccount.ID.self) { ids in
            if let account = state.access?.account(ids.first ?? "") {
                Button("Copy Name") { copy(account.name) }
                if writes, account.editable, !account.builtin {
                    Divider()
                    Button("Grant Privileges…") { sheet = .grant(account) }
                    if account.kind == .user, account.hasPassword { Button("Change Password…") { sheet = .password(account) } }
                    Button(account.kind == .user ? "Drop User…" : "Drop Role…") { sheet = .drop(account) }
                }
            }
        }
        .overlay {
            if state.access == nil {
                ProgressView()
            } else if rows.isEmpty {
                Text(state.filter.isEmpty ? (users ? "No users." : "No roles yet: a role gathers rights to give to many users at once.") : "Nothing matches.")
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .padding(30)
            }
        }
    }

    private func attributes(_ account: SQLAccount) -> String {
        switch state.statements?.dialect {
        case .postgres:
            let summary = account.flagSummary
            if account.kind == .role { return summary.isEmpty ? "—" : summary }
            return summary.isEmpty ? (account.flags.contains(.login) ? "—" : String(localized: "can't sign in")) : summary
        case .clickhouse:
            return account.editable ? "—" : String(localized: "users.xml")
        case .sqlserver:
            if account.kind == .role {
                return account.database.map { String(localized: "database \($0)") } ?? String(localized: "server")
            }
            if account.database != nil { return String(localized: "no login") }
            if account.locked { return String(localized: "disabled") }
            return account.databaseUser == nil ? String(localized: "no user in this database") : "—"
        default:
            return account.locked ? String(localized: "locked") : "—"
        }
    }

    private var footer: some View {
        HStack {
            if state.part == .users {
                Text("\(state.shownUsers.count) of \(state.access?.users.count ?? 0) users")
            } else {
                Text("\(state.shownRoles.count) of \(state.access?.roles.count ?? 0) roles")
            }
            Spacer()
        }
        .font(.caption)
        .foregroundStyle(.secondary)
        .padding(.horizontal, 10)
        .padding(.vertical, 5)
    }

    private func copy(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }
}

// MARK: Account

/// A user or a role beside the table: its attributes, what it is a member of (or who is), and its rights.
private struct SQLAccountView: View {
    let account: SQLAccount
    let access: SQLAccess
    let statements: SQLAccessStatements
    let state: SQLUsersState
    let session: SQLSession
    let writes: Bool
    @Binding var sheet: SQLUsersSheet.Kind?
    @State private var grants: [String]?
    @State private var grantsError: String?

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                header
                if statements.dialect == .postgres { postgresAttributes }
                if !account.facts.isEmpty || (account.kind == .user && statements.dialect != .postgres && statements.dialect != .clickhouse) {
                    section("Account") {
                        if account.kind == .user, statements.dialect == .mysql || statements.dialect == .mariadb {
                            Toggle("Locked: it can't sign in", isOn: Binding(get: { account.locked }, set: { state.change(session, [statements.lock(account, $0)]) }))
                                .disabled(!writes)
                        }
                        if account.kind == .user, statements.dialect == .sqlserver, account.database == nil {
                            Toggle("Disabled: it can't sign in", isOn: Binding(get: { account.locked }, set: { state.change(session, [statements.lock(account, $0)]) }))
                                .disabled(!writes)
                        }
                        Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 12, verticalSpacing: 4) {
                            ForEach(account.facts.indices, id: \.self) { index in
                                GridRow {
                                    Text(verbatim: account.facts[index].0).foregroundStyle(.secondary)
                                    Text(verbatim: account.facts[index].1).textSelection(.enabled)
                                }
                            }
                        }
                    }
                }
                memberOf
                if account.kind == .role { members }
                privileges
                if writes {
                    HStack {
                        if account.kind == .user, account.hasPassword { Button("Change Password…") { sheet = .password(account) } }
                        Button(account.kind == .user ? "Drop User…" : "Drop Role…", role: .destructive) { sheet = .drop(account) }
                    }
                    .controlSize(.small)
                }
            }
            .font(.callout)
            .padding(14)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .task(id: state.loads) { await readGrants() }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(verbatim: account.name).font(.title3.weight(.semibold)).textSelection(.enabled)
            Group {
                if let host = account.host {
                    Text(host == "%" ? String(localized: "Signs in from any host") : String(localized: "Signs in from \(host)"))
                } else if statements.dialect == .sqlserver, account.kind == .role {
                    if let database = account.database {
                        Text("A role of the database \(database): its rights there go to its members.")
                    } else {
                        Text("A server role: its rights on the whole server go to its members.")
                    }
                } else if statements.dialect == .sqlserver, let database = account.database {
                    Text("A user of the database \(database) without a login on the server.")
                } else if account.kind == .role {
                    Text(statements.dialect == .postgres ? "A role: it doesn't sign in; its rights go to its members." : "A role: its rights go to those it is granted to.")
                } else if statements.dialect == .postgres, !account.flags.contains(.login) {
                    Text("Can't sign in.")
                }
            }
            .foregroundStyle(.secondary)
            if account.id == access.signedIn {
                Text("AI Studio is signed in as this account.").font(.caption).foregroundStyle(.secondary)
            }
            if account.builtin {
                Text("The server's own; it isn't changed here.").font(.caption).foregroundStyle(.secondary)
            } else if !account.editable {
                Text("Defined in the server's configuration (users.xml); it is changed there, not here.").font(.caption).foregroundStyle(.orange)
            }
        }
    }

    private var postgresAttributes: some View {
        section("Attributes") {
            let flags: [(SQLAccount.Flag, LocalizedStringKey, LocalizedStringKey)] = [
                (.login, "Can sign in", "LOGIN: a user rather than a role"),
                (.superuser, "Superuser", "SUPERUSER: every check is skipped"),
                (.createdb, "Creates databases", "CREATEDB"),
                (.createrole, "Creates roles", "CREATEROLE: makes, changes and drops other roles"),
                (.replication, "Replication", "REPLICATION: may stream the WAL to a replica or a backup"),
                (.bypassrls, "Bypasses row security", "BYPASSRLS: row-level security policies don't apply to it"),
                (.inherit, "Inherits its roles' rights", "INHERIT: without it, a member has its roles' rights only after SET ROLE"),
            ]
            VStack(alignment: .leading, spacing: 3) {
                ForEach(flags, id: \.0) { flag, title, help in
                    Toggle(title, isOn: Binding(get: { account.flags.contains(flag) }, set: { state.change(session, [statements.set(flag, $0, of: account)]) }))
                        .help(help)
                }
            }
            .toggleStyle(.checkbox)
            .disabled(!writes)
        }
    }

    private var memberOf: some View {
        section("Member Of") {
            if account.memberOf.isEmpty {
                Text(account.kind == .user ? "No roles: only what is granted to it directly." : "No roles.").foregroundStyle(.secondary)
            }
            ForEach(account.memberOf, id: \.self) { id in
                HStack(spacing: 6) {
                    Image(systemName: "person.badge.key").foregroundStyle(.secondary).frame(width: 16)
                    link(id)
                    Spacer()
                    if writes, let role = access.account(id) {
                        Button { state.change(session, [statements.revoke(role, from: account)]) } label: { Image(systemName: "xmark") }
                            .buttonStyle(.borderless)
                            .help("Revoke this role")
                    }
                }
            }
            if writes {
                let open = access.roles.filter { $0.id != account.id && !account.memberOf.contains($0.id) && statements.canGrant($0, to: account) }
                Menu("Grant Role") {
                    ForEach(open.filter { !$0.builtin }) { role in Button(role.id) { grantRole(role) } }
                    let builtin = open.filter(\.builtin)
                    if !builtin.isEmpty {
                        Divider()
                        Menu("Built-in") { ForEach(builtin) { role in Button(role.id) { grantRole(role) } } }
                    }
                }
                .fixedSize()
                .controlSize(.small)
                .disabled(open.isEmpty)
                .help(open.isEmpty ? "No other roles: make one under Roles." : "")
            }
        }
    }

    private func grantRole(_ role: SQLAccount) {
        let roles = account.memberOf.compactMap { access.account($0) } + [role]
        state.change(session, [statements.grant(role, to: account)] + statements.activate(roles, of: account))
    }

    private var members: some View {
        section("Granted To") {
            let members = access.members(of: account)
            if members.isEmpty { Text("Nobody yet.").foregroundStyle(.secondary) }
            FlowLayout(spacing: 6) {
                ForEach(members) { member in link(member.id) }
            }
        }
    }

    /// An account's name that picks it.
    private func link(_ id: String) -> some View {
        Button {
            guard let other = access.account(id) else { return }
            if other.builtin { state.showsBuiltin = true }
            if other.kind == .user { state.part = .users; state.pickedUser = id } else { state.part = .roles; state.pickedRole = id }
        } label: {
            Text(verbatim: id)
        }
        .buttonStyle(.link)
    }

    private var privileges: some View {
        section("Privileges") {
            if let grantsError {
                Text(verbatim: grantsError).foregroundStyle(.red).textSelection(.enabled)
            } else if let grants {
                if grants.isEmpty {
                    Text(account.kind == .user ? "None granted directly." : "None yet.").foregroundStyle(.secondary)
                }
                ForEach(grants, id: \.self) { grant in
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        Text(verbatim: grant)
                            .font(.system(size: 11, design: .monospaced))
                            .textSelection(.enabled)
                            .fixedSize(horizontal: false, vertical: true)
                        Spacer(minLength: 0)
                        if writes, let revoke = SQLAccessStatements.revoking(grant) {
                            Button { state.change(session, [revoke]) } label: { Image(systemName: "xmark") }
                                .buttonStyle(.borderless)
                                .help("Revoke: \(revoke)")
                        }
                    }
                }
            } else {
                ProgressView().controlSize(.small)
            }
            if statements.dialect == .postgres {
                Text("On this database's tables, schemas and itself; an owner's rights on what it owns aren't listed.")
                    .font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if statements.dialect == .sqlserver {
                Text("A login's rights on the server, then its user's in this database: on the database, its schemas and objects.")
                    .font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if writes {
                Button("Grant Privileges…") { sheet = .grant(account) }
                    .controlSize(.small)
            }
        }
    }

    private func readGrants() async {
        do {
            grants = try await session.grants(of: account)
            grantsError = nil
        } catch is CancellationError {
        } catch {
            grantsError = error.localizedDescription
        }
    }

    private func section<Content: View>(_ title: LocalizedStringKey, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title).font(.caption.weight(.semibold)).foregroundStyle(.secondary)
            content()
        }
    }
}

// MARK: Sheets

struct SQLUsersSheet: View {
    enum Kind: Identifiable {
        case newUser, newRole
        case password(SQLAccount)
        case grant(SQLAccount)
        case drop(SQLAccount)

        var id: String {
            switch self {
            case .newUser: "newUser"
            case .newRole: "newRole"
            case .password(let account): "password " + account.id
            case .grant(let account): "grant " + account.id
            case .drop(let account): "drop " + account.id
            }
        }
    }

    let kind: Kind
    let state: SQLUsersState
    let statements: SQLAccessStatements
    let browser: SQLBrowser
    let session: SQLSession
    let close: () -> Void

    @State private var name = ""
    @State private var host = "%"
    @State private var password = ""
    @State private var copied = false
    @State private var flags: Set<SQLAccount.Flag> = []
    @State private var roles: [String] = []
    @State private var target = SQLAccessStatements.Target.table
    @State private var object = ""
    @State private var picked: [String] = []
    @State private var all = false
    @State private var grantable = false
    @State private var typed = ""
    @State private var working = false
    @State private var problem: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 12) {
                Text(title).font(.headline)
                form
            }
            .padding(18)
            MongoSheetFooter(problem: problem, working: working, waiting: waiting) {
                Button("Cancel", action: close).keyboardShortcut(.cancelAction)
                Button(action: run) { Text(actionTitle) }
                    .keyboardShortcut(.defaultAction)
                    .disabled(waiting != nil || working)
            }
        }
        .frame(width: 520)
        .fixedSize(horizontal: false, vertical: true)
        .onAppear(perform: prepare)
    }

    private var title: LocalizedStringKey {
        switch kind {
        case .newUser: "Create a User"
        case .newRole: "Create a Role"
        case .password(let account): "New Password for \(account.id)"
        case .grant(let account): "Grant Privileges to \(account.id)"
        case .drop(let account): account.kind == .user ? "Drop \(account.id)?" : "Drop the Role \(account.id)?"
        }
    }

    private var actionTitle: LocalizedStringKey {
        switch kind {
        case .newUser, .newRole: "Create"
        case .password: "Change Password"
        case .grant: "Grant"
        case .drop: "Drop"
        }
    }

    private func prepare() {
        switch kind {
        case .newUser, .password:
            password = MongoSession.generatedPassword()
        case .grant:
            target = statements.targets[0]
            object = defaultObject(for: target)
        default:
            break
        }
    }

    /// The first table, schema or the connection's database, to start from.
    private func defaultObject(for target: SQLAccessStatements.Target) -> String {
        let schemas = browser.schemas
        let database = browser.entry.connection.database
        switch target {
        case .table:
            let schema = schemas.first { $0.schema == "public" || $0.schema == "dbo" } ?? schemas.first { !$0.objects.isEmpty }
            return schema.flatMap { schema in schema.objects.first.map { "\(schema.schema).\($0.name)" } } ?? ""
        case .schemaTables, .schema:
            if let usual = ["public", "dbo"].first(where: { name in schemas.contains { $0.schema == name } }) { return usual }
            return schemas.first?.schema ?? ""
        case .database:
            return database.isEmpty ? schemas.first?.schema ?? "" : database
        case .everything:
            return ""
        }
    }

    private var chosen: [String] {
        // SQL Server's ALL is deprecated; CONTROL is everything on what it is granted on.
        if all { return [statements.dialect == .clickhouse ? "ALL" : statements.dialect == .sqlserver ? "CONTROL" : "ALL PRIVILEGES"] }
        return statements.privileges(on: target).filter { picked.contains($0) }
    }

    private var waiting: String? {
        let access = state.access
        switch kind {
        case .newUser, .newRole:
            let name = name.trimmingCharacters(in: .whitespaces)
            if name.isEmpty { return String(localized: kind.isUser ? "Name the user." : "Name the role.") }
            let id = kind.isUser && state.hasHosts ? "\(name)@\(host)" : (statements.dialect == .mysql ? "\(name)@%" : name)
            if access?.account(id) != nil { return String(localized: "\(id) exists already.") }
            if kind.isUser {
                if state.hasHosts, host.trimmingCharacters(in: .whitespaces).isEmpty { return String(localized: "Say where it signs in from: % is any host.") }
                if password.isEmpty { return String(localized: "Give it a password.") }
            }
            return nil
        case .password:
            return password.isEmpty ? String(localized: "Type the new password.") : nil
        case .grant:
            if target != .everything, object.trimmingCharacters(in: .whitespaces).isEmpty { return String(localized: "Name what the privileges are on.") }
            if target == .table, !object.contains(".") {
                return String(localized: statements.dialect == .postgres || statements.dialect == .sqlserver ? "Name the table as schema.table." : "Name the table as database.table.")
            }
            return chosen.isEmpty ? String(localized: "Choose the privileges.") : nil
        case .drop(let account):
            return typed == account.name ? nil : String(localized: "Type the name to drop it.")
        }
    }

    @ViewBuilder private var form: some View {
        switch kind {
        case .newUser:
            Form {
                TextField("Name", text: $name)
                if state.hasHosts {
                    TextField("From Host", text: $host, prompt: Text(verbatim: "%"))
                }
                passwordField
                if statements.dialect == .postgres {
                    LabeledContent("May") {
                        VStack(alignment: .leading, spacing: 3) {
                            flagToggle(.createdb, "Create databases")
                            flagToggle(.createrole, "Create roles")
                            flagToggle(.superuser, "Do anything (superuser)")
                        }
                        .toggleStyle(.checkbox)
                    }
                }
                LabeledContent("Roles") { rolesList }
            }
            .formStyle(.columns)
            caption(state.hasHosts ? "% is any host; an address or a pattern such as 10.0.% limits where it signs in from. It gets only the roles' rights until privileges are granted."
                                   : "It gets only the roles' rights until privileges are granted to it.")
        case .newRole:
            Form { TextField("Name", text: $name) }
                .formStyle(.columns)
            caption("A role gathers privileges; granting it to users gives them all at once. Its privileges are granted once it exists.")
        case .password(let account):
            Form { passwordField }
                .formStyle(.columns)
            if account.id == state.access?.signedIn {
                caption("AI Studio signs in as this account: change its password in the project's database server too, or the next connection fails.")
            }
        case .grant(let account):
            Form {
                Picker("Granted On", selection: $target) {
                    ForEach(statements.targets) { target in Text(targetTitle(target)).tag(target) }
                }
                .onChange(of: target) { _, new in
                    object = defaultObject(for: new)
                    picked = picked.filter { statements.privileges(on: new).contains($0) }
                }
                if target != .everything {
                    TextField(targetField, text: $object, prompt: Text(verbatim: statements.example(of: target)))
                        .font(.system(size: 12, design: .monospaced))
                }
                LabeledContent("Privileges") {
                    VStack(alignment: .leading, spacing: 6) {
                        Toggle("All of them", isOn: $all).toggleStyle(.checkbox)
                        FlowLayout(spacing: 6) {
                            ForEach(statements.privileges(on: target), id: \.self) { privilege in
                                Toggle(privilege, isOn: Binding(get: { picked.contains(privilege) },
                                                                set: { if $0 { picked.append(privilege) } else { picked.removeAll { $0 == privilege } } }))
                                    .toggleStyle(.button)
                                    .controlSize(.small)
                            }
                        }
                        .disabled(all)
                    }
                }
                Toggle("May grant them on", isOn: $grantable)
                    .toggleStyle(.checkbox)
                    .help("WITH GRANT OPTION")
            }
            .formStyle(.columns)
            if waiting == nil {
                Text(verbatim: statements.grant(chosen, on: target, object, to: account, grantable: grantable))
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
            }
        case .drop(let account):
            VStack(alignment: .leading, spacing: 8) {
                Text(verbatim: dropWarning(account)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                TextField(text: $typed, prompt: Text(verbatim: account.name)) { Text("Name") }
                    .textFieldStyle(.roundedBorder)
            }
        }
    }

    private func targetTitle(_ target: SQLAccessStatements.Target) -> LocalizedStringKey {
        switch target {
        case .table: "A table"
        case .schemaTables: "Every table of a schema"
        case .schema: "A schema"
        case .database: "A database"
        case .everything: "Everything"
        }
    }

    private var targetField: LocalizedStringKey {
        switch target {
        case .table: "Table"
        case .schemaTables, .schema: "Schema"
        default: "Database"
        }
    }

    private func dropWarning(_ account: SQLAccount) -> String {
        if account.id == state.access?.signedIn {
            return String(localized: "AI Studio is signed in as this account; once it's dropped the connection stops working.")
        }
        if account.kind == .role {
            let count = state.access?.members(of: account).count ?? 0
            return count == 0 ? String(localized: "Nobody has it.") : String(localized: "\(count) accounts lose it and what it allows.")
        }
        if statements.dialect == .postgres {
            return String(localized: "It can't be dropped while it owns something: give that to another role first (REASSIGN OWNED BY).")
        }
        if statements.dialect == .sqlserver, account.database == nil {
            return String(localized: "The login and its user in this database are dropped; its users in other databases stay, without a login.")
        }
        return String(localized: "Whoever signs in as it can't any more.")
    }

    private func flagToggle(_ flag: SQLAccount.Flag, _ title: LocalizedStringKey) -> some View {
        Toggle(title, isOn: Binding(get: { flags.contains(flag) }, set: { if $0 { flags.insert(flag) } else { flags.remove(flag) } }))
    }

    private var passwordField: some View {
        LabeledContent("Password") {
            HStack(spacing: 6) {
                TextField("Password", text: $password)
                    .labelsHidden()
                    .font(.system(size: 12, design: .monospaced))
                Button("Generate") {
                    password = MongoSession.generatedPassword()
                    copied = false
                }
                Button(copied ? "Copied" : "Copy") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(password, forType: .string)
                    copied = true
                }
                .disabled(password.isEmpty)
            }
            .controlSize(.small)
        }
    }

    private var rolesList: some View {
        VStack(alignment: .leading, spacing: 4) {
            ForEach(roles, id: \.self) { role in
                HStack(spacing: 4) {
                    Text(verbatim: role)
                    Button { roles.removeAll { $0 == role } } label: { Image(systemName: "xmark") }
                        .buttonStyle(.borderless)
                        .help("Leave it out")
                }
            }
            let open = (state.access?.roles ?? []).filter { !roles.contains($0.id) }
            Menu(roles.isEmpty ? "Add a Role" : "Add Another") {
                ForEach(open.filter { !$0.builtin }) { role in Button(role.id) { roles.append(role.id) } }
                let builtin = open.filter(\.builtin)
                if !builtin.isEmpty {
                    Divider()
                    Menu("Built-in") { ForEach(builtin) { role in Button(role.id) { roles.append(role.id) } } }
                }
            }
            .fixedSize()
            .controlSize(.small)
            .disabled(open.isEmpty)
        }
    }

    private func caption(_ text: LocalizedStringKey) -> some View {
        Text(text).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
    }

    private func run() {
        working = true
        problem = nil
        let name = name.trimmingCharacters(in: .whitespaces)
        let host = host.trimmingCharacters(in: .whitespaces)
        var work: [String] = []
        var pick: (SQLUsersState.Part, String)?
        switch kind {
        case .newUser:
            work.append(statements.createUser(name, host: state.hasHosts ? host : nil, password: password, flags: flags))
            var user = SQLAccount(name: name, host: state.hasHosts ? host : nil, kind: .user)
            user.flags = flags
            // SQL Server's new login comes with its user in this database, which the database's roles go to.
            if statements.dialect == .sqlserver { user.databaseUser = name }
            let granted = roles.compactMap { state.access?.account($0) }
            work += granted.map { statements.grant($0, to: user) } + statements.activate(granted, of: user)
            pick = (.users, user.id)
        case .newRole:
            work.append(statements.createRole(name))
            pick = (.roles, statements.dialect == .mysql ? "\(name)@%" : name)
        case .password(let account):
            work.append(statements.password(of: account, password))
        case .grant(let account):
            work.append(statements.grant(chosen, on: target, object, to: account, grantable: grantable))
        case .drop(let account):
            work.append(statements.drop(account))
        }
        Task {
            do {
                try await session.change(work)
                await state.load(session)
                if let (part, id) = pick {
                    state.part = part
                    // SQL Server's database roles are known by their database too: the one of that name, then.
                    let found = state.access?.account(id)?.id
                        ?? state.access?.accounts.first { $0.name == name && ($0.kind == .role) == (part == .roles) }?.id ?? id
                    if part == .users { state.pickedUser = found } else { state.pickedRole = found }
                }
                close()
            } catch {
                problem = error.localizedDescription
                await state.load(session)
            }
            working = false
        }
    }
}

private extension SQLUsersSheet.Kind {
    var isUser: Bool { if case .newUser = self { true } else { false } }
}
