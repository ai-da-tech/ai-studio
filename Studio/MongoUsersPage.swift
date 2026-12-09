import AppKit
import Databases
import StudioArt
import SwiftUI

typealias MongoUser = MongoSession.DatabaseUser
typealias MongoRole = MongoSession.DatabaseRole
typealias MongoRoleRef = MongoSession.RoleRef

extension MongoSession.DatabaseRole {
    /// Custom roles before built-in ones.
    var kindOrder: Int { isBuiltin ? 1 : 0 }
}

/// A MongoDB's users and roles, as the mongo-compass extension's Users & roles tab has them: every user with its
/// roles — granted, revoked, a new password, dropped — and the roles, built-in and custom, with their privileges
/// and what they inherit. Changes only where the connection isn't read-only.
@MainActor
@Observable
final class MongoUsersState {
    enum Part: String { case users, roles }

    var part = Part.users
    var filter = ""
    var showsBuiltin = false
    var pickedUser: MongoUser.ID?
    var pickedRole: MongoRole.ID?
    private(set) var users: [MongoUser]?
    private(set) var roles: [MongoRole] = []
    private(set) var signedIn: [String] = []
    private(set) var error: String?
    private(set) var isLoading = false
    var problem: String?

    func load(_ session: MongoSession, databases: [String]) async {
        isLoading = true
        defer { isLoading = false }
        do {
            users = try await session.users()
            error = nil
        } catch is CancellationError {
            return
        } catch {
            self.error = error.localizedDescription
        }
        roles = (try? await session.roles(in: databases)) ?? roles
        signedIn = (try? await session.signedIn().users) ?? signedIn
    }

    var shownUsers: [MongoUser] {
        let filter = filter.trimmingCharacters(in: .whitespaces).lowercased()
        return (users ?? []).filter { filter.isEmpty || $0.id.lowercased().contains(filter) || $0.roles.contains { $0.text.lowercased().contains(filter) } }
    }

    var shownRoles: [MongoRole] {
        let filter = filter.trimmingCharacters(in: .whitespaces).lowercased()
        return roles.filter { (showsBuiltin || !$0.isBuiltin) && (filter.isEmpty || $0.id.lowercased().contains(filter)) }
    }

    var customRoles: [MongoRole] { roles.filter { !$0.isBuiltin } }

    func role(_ ref: MongoRoleRef) -> MongoRole? {
        roles.first { $0.role == ref.role && ($0.db == ref.db || ($0.isBuiltin && MongoSession.databaseRoles.contains(ref.role))) }
    }

    /// Runs a change, then reads the users and roles again; a failure shows in an alert.
    func change(_ session: MongoSession, databases: [String], _ work: @escaping () async throws -> Void) {
        Task {
            do {
                try await work()
            } catch {
                problem = error.localizedDescription
            }
            await load(session, databases: databases)
        }
    }
}

struct MongoUsersPage: View {
    let browser: MongoBrowser
    let session: MongoSession
    @State private var state = MongoUsersState()
    @State private var userOrder = [KeyPathComparator(\MongoUser.db), KeyPathComparator(\MongoUser.user)]
    @State private var roleOrder = [KeyPathComparator(\MongoRole.kindOrder), KeyPathComparator(\MongoRole.db), KeyPathComparator(\MongoRole.role)]
    @State private var sheet: MongoUsersSheet.Kind?

    private var databases: [String] { browser.databases.map(\.name) }
    private var writes: Bool { !browser.connection.readOnly }

    var body: some View {
        VStack(spacing: 0) {
            bar
            Rectangle().fill(StudioColor.hairline).frame(height: 1)
            if let error = state.error, state.users == nil {
                ContentUnavailableView {
                    Label("The users can't be read", systemImage: "person.2.slash")
                } description: {
                    Text(verbatim: error)
                } actions: {
                    Button("Read Again") { Task { await state.load(session, databases: databases) } }
                }
            } else if state.part == .users {
                RememberedSplit(storageKey: "MongoUserShare", minLeading: 380, minTrailing: 300, defaultFraction: 0.4, hidesTrailing: picked == nil) {
                    VStack(spacing: 0) {
                        userTable
                        Rectangle().fill(StudioColor.hairline).frame(height: 1)
                        footer(Text("\(state.shownUsers.count) of \(state.users?.count ?? 0) users"))
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } trailing: {
                    if let picked {
                        MongoUserView(user: picked, state: state, writes: writes, grant: { grant($0, to: picked) }, revoke: { revoke($0, from: picked) },
                                      password: { sheet = .password(picked) }, drop: { sheet = .dropUser(picked) })
                            .id(picked.id)
                    } else {
                        Color.clear
                    }
                }
            } else {
                RememberedSplit(storageKey: "MongoRoleShare", minLeading: 380, minTrailing: 300, defaultFraction: 0.45, hidesTrailing: pickedRole == nil) {
                    VStack(spacing: 0) {
                        roleTable
                        Rectangle().fill(StudioColor.hairline).frame(height: 1)
                        footer(Text("\(state.shownRoles.count) of \(state.roles.count) roles"))
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } trailing: {
                    if let pickedRole {
                        MongoRoleView(role: pickedRole, state: state, writes: writes) { sheet = .dropRole(pickedRole) }
                            .id(pickedRole.id)
                    } else {
                        Color.clear
                    }
                }
            }
        }
        .task {
            await state.load(session, databases: databases)
            #if DEBUG
            // `-StudioMongoUsers roles` opens the roles, `user:name@db` or `role:name@db` picks one, `newUser` / `newRole` opens the sheet.
            if let wanted = UserDefaults.standard.string(forKey: "StudioMongoUsers") {
                if wanted == "roles" { state.part = .roles }
                if wanted.hasPrefix("user:") { state.pickedUser = String(wanted.dropFirst(5)) }
                if wanted.hasPrefix("role:") { state.part = .roles; state.showsBuiltin = true; state.pickedRole = String(wanted.dropFirst(5)) }
                if wanted == "newUser" { sheet = .newUser }
                if wanted == "newRole" { state.part = .roles; sheet = .newRole }
            }
            #endif
        }
        .alert("It didn't work", isPresented: Binding(get: { state.problem != nil }, set: { if !$0 { state.problem = nil } })) {
            Button("OK") { state.problem = nil }
        } message: {
            Text(verbatim: state.problem ?? "")
        }
        .sheet(item: $sheet) { kind in
            MongoUsersSheet(kind: kind, state: state, session: session, databases: databases) { sheet = nil }
        }
    }

    private var picked: MongoUser? { state.users?.first { $0.id == state.pickedUser } }
    private var pickedRole: MongoRole? { state.roles.first { $0.id == state.pickedRole } }

    private var bar: some View {
        HStack(spacing: 8) {
            Picker("Show", selection: $state.part) {
                Text("Users").tag(MongoUsersState.Part.users)
                Text("Roles").tag(MongoUsersState.Part.roles)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .fixedSize()
            if !state.signedIn.isEmpty {
                Text("Signed in as \(state.signedIn.joined(separator: ", "))")
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            Spacer()
            if state.isLoading { ProgressView().controlSize(.mini) }
            if state.part == .roles {
                Toggle("Built-in roles", isOn: $state.showsBuiltin)
                    .toggleStyle(.checkbox)
                    .help("The roles MongoDB has itself, such as readWrite and clusterMonitor")
            }
            TextField("Filter", text: $state.filter, prompt: Text("Filter"))
                .textFieldStyle(.roundedBorder)
                .frame(width: 160)
            Button { Task { await state.load(session, databases: databases) } } label: { Image(systemName: "arrow.clockwise") }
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
                    .help("The project's MongoDB server is read-only, so this page changes nothing either.")
            }
        }
        .font(.system(size: 12))
        .buttonStyle(.borderless)
        .controlSize(.small)
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
    }

    private var userTable: some View {
        Table(state.shownUsers.sorted(using: userOrder), selection: $state.pickedUser, sortOrder: $userOrder) {
            TableColumn("User", value: \.user) { user in
                HStack(spacing: 4) {
                    Text(verbatim: user.user).lineLimit(1)
                    if state.signedIn.contains(user.id) {
                        Text("you").font(.caption2).foregroundStyle(.secondary)
                    }
                }
            }
            .width(min: 100, ideal: 160)
            TableColumn("Database", value: \.db) { user in
                Text(verbatim: user.db).foregroundStyle(.secondary)
            }
            .width(min: 60, ideal: 90)
            TableColumn("Roles") { user in
                Text(verbatim: user.roles.isEmpty ? "—" : user.roles.map(\.text).joined(separator: ", "))
                    .foregroundStyle(user.roles.isEmpty ? .tertiary : .primary)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .help(user.roles.map(\.text).joined(separator: "\n"))
            }
            .width(min: 120, ideal: 260)
        }
        .contextMenu(forSelectionType: MongoUser.ID.self) { ids in
            if let user = state.users?.first(where: { ids.first == $0.id }) {
                Button("Copy Name") { copy(user.user) }
                if writes {
                    Divider()
                    Button("Change Password…") { sheet = .password(user) }
                    Button("Drop User…") { sheet = .dropUser(user) }
                }
            }
        }
        .overlay {
            if state.users?.isEmpty == true {
                Text("No users. Without them the server lets anyone in, if access control is off.")
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .padding(30)
            } else if state.users == nil {
                ProgressView()
            }
        }
    }

    private var roleTable: some View {
        Table(state.shownRoles.sorted(using: roleOrder), selection: $state.pickedRole, sortOrder: $roleOrder) {
            TableColumn("Role", value: \.role) { role in
                Text(verbatim: role.role).lineLimit(1)
            }
            .width(min: 100, ideal: 170)
            TableColumn("Database", value: \.db) { role in
                Text(verbatim: role.db).foregroundStyle(.secondary)
            }
            .width(min: 60, ideal: 90)
            TableColumn("Kind", value: \.kindOrder) { role in
                Text(role.isBuiltin ? "Built-in" : "Custom").foregroundStyle(role.isBuiltin ? .secondary : .primary)
            }
            .width(min: 50, ideal: 70)
            TableColumn("Inherits") { role in
                Text(verbatim: role.roles.isEmpty ? "—" : role.roles.map(\.text).joined(separator: ", "))
                    .foregroundStyle(role.roles.isEmpty ? .tertiary : .secondary)
                    .lineLimit(1)
            }
            .width(min: 80, ideal: 180)
        }
        .contextMenu(forSelectionType: MongoRole.ID.self) { ids in
            if let role = state.roles.first(where: { ids.first == $0.id }) {
                Button("Copy Name") { copy(role.role) }
                if writes, !role.isBuiltin {
                    Divider()
                    Button("Drop Role…") { sheet = .dropRole(role) }
                }
            }
        }
        .overlay {
            if state.shownRoles.isEmpty, state.users != nil {
                VStack(spacing: 8) {
                    Text(state.showsBuiltin ? "No roles match." : "No custom roles. Built-in ones are shown with the checkbox above.")
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                }
                .padding(30)
            }
        }
    }

    private func footer(_ count: Text) -> some View {
        HStack {
            count
            Spacer()
        }
        .font(.caption)
        .foregroundStyle(.secondary)
        .padding(.horizontal, 10)
        .padding(.vertical, 5)
    }

    private func grant(_ role: MongoRoleRef, to user: MongoUser) {
        state.change(session, databases: databases) { try await session.grant([role], to: user.user, in: user.db) }
    }

    private func revoke(_ role: MongoRoleRef, from user: MongoUser) {
        state.change(session, databases: databases) { try await session.revoke([role], from: user.user, in: user.db) }
    }

    private func copy(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }
}

/// The roles one can pick for a user or to inherit: the database's own, admin's, the custom ones, or one typed.
struct MongoRoleMenu: View {
    let title: LocalizedStringKey
    /// The user's or the role's database.
    let database: String
    let state: MongoUsersState
    /// Roles outside `database` may be picked (users, and roles of admin).
    let anyDatabase: Bool
    let taken: [MongoRoleRef]
    let pick: (MongoRoleRef) -> Void

    var body: some View {
        Menu {
            Section(database) {
                ForEach(MongoSession.databaseRoles + state.customRoles.filter { $0.db == database }.map(\.role), id: \.self) { role in
                    item(MongoRoleRef(role: role, db: database))
                }
            }
            if anyDatabase {
                if database != "admin" {
                    Section(MongoUsersSheet.admin) {
                        ForEach(MongoSession.databaseRoles + MongoSession.adminRoles, id: \.self) { role in
                            item(MongoRoleRef(role: role, db: "admin"))
                        }
                    }
                } else {
                    Section("Every database") {
                        ForEach(MongoSession.adminRoles, id: \.self) { role in item(MongoRoleRef(role: role, db: "admin")) }
                    }
                }
                let others = state.customRoles.filter { $0.db != database && $0.db != "admin" }
                if !others.isEmpty {
                    Section("Custom") {
                        ForEach(others) { role in item(role.ref) }
                    }
                }
                Divider()
                Button("Another Role…") {
                    guard let text = TextPrompt.ask(String(localized: "Grant a Role"), detail: String(localized: "As role@database; without @ it's in \(database)."), value: ""),
                          let role = MongoRoleRef.parse(text, database: database).first else { return }
                    pick(role)
                }
            }
        } label: {
            Label(title, systemImage: "plus")
        }
        .fixedSize()
    }

    private func item(_ role: MongoRoleRef) -> some View {
        Button(role.role) { pick(role) }
            .disabled(taken.contains(role))
    }
}

/// A user: its roles (each revoked with ×, more granted), its mechanisms and custom data; password and drop.
private struct MongoUserView: View {
    let user: MongoUser
    let state: MongoUsersState
    let writes: Bool
    let grant: (MongoRoleRef) -> Void
    let revoke: (MongoRoleRef) -> Void
    let password: () -> Void
    let drop: () -> Void

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(verbatim: user.user).font(.title3.weight(.semibold)).textSelection(.enabled)
                    Text("Signs in to \(user.db)").foregroundStyle(.secondary)
                    if state.signedIn.contains(user.id) {
                        Text("AI Studio is signed in as this user.").font(.caption).foregroundStyle(.secondary)
                    }
                }
                section("Roles") {
                    if user.roles.isEmpty {
                        Text("No roles: it can sign in and do nothing else.").foregroundStyle(.secondary)
                    }
                    ForEach(user.roles) { role in
                        HStack(spacing: 6) {
                            Image(systemName: state.role(role)?.isBuiltin == false ? "person.badge.key" : "key")
                                .foregroundStyle(.secondary)
                                .frame(width: 16)
                            Text(verbatim: role.role)
                            Text(verbatim: "@" + role.db).foregroundStyle(.secondary)
                            Spacer()
                            if writes {
                                Button { revoke(role) } label: { Image(systemName: "xmark") }
                                    .buttonStyle(.borderless)
                                    .help("Revoke this role")
                            }
                        }
                        .help(MongoRoleSummary.text(role, state))
                    }
                    if writes {
                        MongoRoleMenu(title: "Grant Role", database: user.db, state: state, anyDatabase: true, taken: user.roles, pick: grant)
                            .padding(.top, 2)
                    }
                }
                section("Sign-in") {
                    Text(verbatim: user.mechanisms.isEmpty ? "—" : user.mechanisms.joined(separator: ", "))
                        .foregroundStyle(user.mechanisms.isEmpty ? .secondary : .primary)
                }
                if let custom = user.customData {
                    section("Custom Data") {
                        Text(verbatim: custom).font(.system(size: 11.5, design: .monospaced)).textSelection(.enabled)
                    }
                }
                if writes {
                    HStack {
                        Button("Change Password…", action: password)
                        Button("Drop User…", role: .destructive, action: drop)
                    }
                    .controlSize(.small)
                }
            }
            .padding(14)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func section<Content: View>(_ title: LocalizedStringKey, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title).font(.caption.weight(.semibold)).foregroundStyle(.secondary)
            content()
        }
    }
}

enum MongoRoleSummary {
    /// What a role gives, for a tooltip: its privileges' resources, and what it inherits.
    @MainActor
    static func text(_ ref: MongoRoleRef, _ state: MongoUsersState) -> String {
        guard let role = state.role(ref) else { return ref.text }
        var lines = role.privileges.prefix(8).map { "\($0.resource): \($0.actions.prefix(6).joined(separator: ", "))\($0.actions.count > 6 ? "…" : "")" }
        if role.privileges.count > 8 { lines.append("…") }
        if !role.roles.isEmpty { lines.append(String(localized: "Inherits \(role.roles.map(\.text).joined(separator: ", "))")) }
        return lines.isEmpty ? ref.text : lines.joined(separator: "\n")
    }
}

/// A role: its privileges (resource → actions), what it inherits, the users granted it; a custom one can be dropped.
private struct MongoRoleView: View {
    let role: MongoRole
    let state: MongoUsersState
    let writes: Bool
    let drop: () -> Void

    private var holders: [MongoUser] { (state.users ?? []).filter { $0.roles.contains(role.ref) } }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(verbatim: role.role).font(.title3.weight(.semibold)).textSelection(.enabled)
                    Text(role.isBuiltin ? "Built into MongoDB · \(role.db)" : "Custom role in \(role.db)").foregroundStyle(.secondary)
                }
                section("Privileges") {
                    if role.privileges.isEmpty {
                        Text(role.roles.isEmpty ? "None." : "None of its own; it has those of the roles it inherits.").foregroundStyle(.secondary)
                    }
                    ForEach(Array(role.privileges.enumerated()), id: \.offset) { _, privilege in
                        VStack(alignment: .leading, spacing: 2) {
                            Text(verbatim: privilege.resource)
                                .font(.system(size: 11.5, design: .monospaced).weight(.medium))
                                .help(resourceHelp(privilege.resource))
                            Text(verbatim: privilege.actions.joined(separator: ", "))
                                .font(.callout)
                                .foregroundStyle(.secondary)
                                .textSelection(.enabled)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    if role.inheritedPrivileges > 0, !role.roles.isEmpty {
                        Text("And \(role.inheritedPrivileges) through the roles it inherits.").font(.caption).foregroundStyle(.secondary)
                    }
                }
                if !role.roles.isEmpty {
                    section("Inherits") {
                        ForEach(role.roles) { inherited in
                            Button {
                                if let found = state.role(inherited) {
                                    if found.isBuiltin { state.showsBuiltin = true }
                                    state.pickedRole = found.id
                                }
                            } label: {
                                HStack(spacing: 0) {
                                    Text(verbatim: inherited.role)
                                    Text(verbatim: "@" + inherited.db).foregroundStyle(.secondary)
                                }
                            }
                            .buttonStyle(.link)
                            .help("Show this role")
                        }
                    }
                }
                section("Users Granted It") {
                    if holders.isEmpty {
                        Text("None directly.").foregroundStyle(.secondary)
                    }
                    ForEach(holders) { user in
                        Button {
                            state.part = .users
                            state.pickedUser = user.id
                        } label: {
                            HStack(spacing: 0) {
                                Text(verbatim: user.user)
                                Text(verbatim: "@" + user.db).foregroundStyle(.secondary)
                            }
                        }
                        .buttonStyle(.link)
                        .help("Show this user")
                    }
                }
                if writes, !role.isBuiltin {
                    Button("Drop Role…", role: .destructive, action: drop).controlSize(.small)
                }
            }
            .padding(14)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func resourceHelp(_ resource: String) -> String {
        switch resource {
        case "cluster": String(localized: "The cluster itself: its servers, shards and replication")
        case "any resource": String(localized: "Everything, the server's own collections too")
        case "*.*": String(localized: "Every collection of every database, but not the server's own")
        default:
            if resource.hasPrefix("*.") { String(localized: "Collections of this name in every database") }
            else if resource.hasSuffix(".*") { String(localized: "Every collection of this database") }
            else { String(localized: "This collection") }
        }
    }

    private func section<Content: View>(_ title: LocalizedStringKey, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title).font(.caption.weight(.semibold)).foregroundStyle(.secondary)
            content()
        }
    }
}

// MARK: - Sheets

struct MongoUsersSheet: View {
    static let admin = "admin"
    enum Kind: Identifiable {
        case newUser, newRole
        case password(MongoUser)
        case dropUser(MongoUser)
        case dropRole(MongoRole)

        var id: String {
            switch self {
            case .newUser: "newUser"
            case .newRole: "newRole"
            case .password(let user): "password " + user.id
            case .dropUser(let user): "dropUser " + user.id
            case .dropRole(let role): "dropRole " + role.id
            }
        }
    }

    let kind: Kind
    let state: MongoUsersState
    let session: MongoSession
    let databases: [String]
    let close: () -> Void

    @State private var database = "admin"
    @State private var name = ""
    @State private var password = ""
    @State private var roles: [MongoRoleRef] = []
    @State private var privileges = ""
    @State private var typed = ""
    @State private var working = false
    @State private var problem: String?
    @State private var copied = false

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
        .onAppear {
            if case .newRole = kind { privileges = Self.template(database) }
            if case .newUser = kind { password = MongoSession.generatedPassword() }
            if case .password = kind { password = MongoSession.generatedPassword() }
        }
    }

    static func template(_ database: String) -> String {
        "[\n  { resource: { db: \"\(database)\", collection: \"\" }, actions: [\"find\"] }\n]"
    }

    private var title: LocalizedStringKey {
        switch kind {
        case .newUser: "Create a User"
        case .newRole: "Create a Role"
        case .password(let user): "New Password for \(user.id)"
        case .dropUser(let user): "Drop \(user.id)?"
        case .dropRole(let role): "Drop \(role.id)?"
        }
    }

    private var actionTitle: LocalizedStringKey {
        switch kind {
        case .newUser, .newRole: "Create"
        case .password: "Change Password"
        case .dropUser, .dropRole: "Drop"
        }
    }

    /// Why the main button waits.
    private var waiting: String? {
        switch kind {
        case .newUser:
            if name.isEmpty { return String(localized: "Name the user.") }
            if let problem = MongoSession.problem(withUserName: name) { return problem }
            if password.isEmpty { return String(localized: "Give it a password.") }
            if state.users?.contains(where: { $0.user == name && $0.db == database }) == true { return String(localized: "\(name)@\(database) exists already.") }
            return nil
        case .newRole:
            if name.isEmpty { return String(localized: "Name the role.") }
            if let problem = MongoSession.problem(withRoleName: name) { return problem }
            if state.roles.contains(where: { $0.role == name && $0.db == database }) { return String(localized: "\(name)@\(database) exists already.") }
            if (try? MongoShell.document(privileges, fallback: .array([]))).map({ if case .array = $0 { true } else { false } }) != true {
                return String(localized: "The privileges aren't an array as mongosh writes it.")
            }
            return nil
        case .password:
            return password.isEmpty ? String(localized: "Type the new password.") : nil
        case .dropUser(let user):
            return typed == user.user ? nil : String(localized: "Type the user's name to drop it.")
        case .dropRole(let role):
            return typed == role.role ? nil : String(localized: "Type the role's name to drop it.")
        }
    }

    @ViewBuilder private var form: some View {
        switch kind {
        case .newUser:
            Form {
                databasePicker
                TextField("Name", text: $name)
                passwordField
                LabeledContent("Roles") {
                    rolesList(anyDatabase: true)
                }
            }
            .formStyle(.columns)
            Text("The user signs in to its database (authSource) and can be given roles in any.")
                .font(.caption).foregroundStyle(.secondary)
        case .newRole:
            Form {
                databasePicker
                TextField("Name", text: $name)
                LabeledContent("Inherits") {
                    rolesList(anyDatabase: database == "admin")
                }
            }
            .formStyle(.columns)
            .onChange(of: database) { old, new in
                if new != "admin" { roles.removeAll { $0.db != new } }
                // The example follows the database until it's edited.
                if privileges == Self.template(old) { privileges = Self.template(new) }
            }
            VStack(alignment: .leading, spacing: 4) {
                Text("Privileges").font(.callout)
                TextEditor(text: $privileges)
                    .font(.system(size: 12, design: .monospaced))
                    .frame(height: 110)
                    .scrollContentBackground(.hidden)
                    .padding(4)
                    .background(Color(nsColor: .textBackgroundColor).opacity(0.5), in: RoundedRectangle(cornerRadius: 6))
                Text(database == "admin" ? "An array of { resource, actions }; collection \"\" means all of a database's, db \"\" every database's, { cluster: true } the cluster."
                                         : "An array of { resource, actions } on \(database)'s collections; collection \"\" means all of them. A role outside admin inherits only roles of its own database.")
                    .font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        case .password(let user):
            Form { passwordField }
                .formStyle(.columns)
            if state.signedIn.contains(user.id) {
                Text("AI Studio signs in as this user: change its password in the project's MongoDB server too, or the next connection fails.")
                    .font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        case .dropUser(let user):
            dropForm(user.user, warning: state.signedIn.contains(user.id)
                     ? String(localized: "AI Studio is signed in as this user; once it's dropped the connection stops working.")
                     : String(localized: "Whoever signs in as it can't any more."))
        case .dropRole(let role):
            let holders = (state.users ?? []).filter { $0.roles.contains(role.ref) }.count
            dropForm(role.role, warning: holders == 0 ? String(localized: "No user has it directly.")
                                                      : String(localized: "\(holders) users lose it and what it allows."))
        }
    }

    private var databasePicker: some View {
        Picker("Database", selection: $database) {
            ForEach(Array(Set(databases + ["admin"])).sorted(), id: \.self) { Text(verbatim: $0).tag($0) }
        }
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

    private func rolesList(anyDatabase: Bool) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            ForEach(roles) { role in
                HStack(spacing: 4) {
                    Text(verbatim: role.role)
                    Text(verbatim: "@" + role.db).foregroundStyle(.secondary)
                    Button { roles.removeAll { $0 == role } } label: { Image(systemName: "xmark") }
                        .buttonStyle(.borderless)
                        .help("Leave it out")
                }
            }
            MongoRoleMenu(title: roles.isEmpty ? "Add a Role" : "Add Another", database: database, state: state, anyDatabase: anyDatabase,
                          taken: roles) { roles.append($0) }
                .controlSize(.small)
        }
    }

    private func dropForm(_ name: String, warning: String) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(verbatim: warning).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            TextField(text: $typed, prompt: Text(verbatim: name)) { Text("Name") }
                .textFieldStyle(.roundedBorder)
        }
    }

    private func run() {
        working = true
        problem = nil
        let (name, database, password, roles, privileges) = (name, database, password, roles, privileges)
        Task {
            do {
                switch kind {
                case .newUser:
                    try await session.createUser(name, in: database, password: password, roles: roles)
                    state.pickedUser = "\(name)@\(database)"
                case .newRole:
                    try await session.createRole(name, in: database, privileges: privileges, inherits: roles)
                    state.pickedRole = "\(name)@\(database)"
                case .password(let user):
                    try await session.changePassword(of: user.user, in: user.db, to: password)
                case .dropUser(let user):
                    try await session.dropUser(user.user, in: user.db)
                    state.pickedUser = nil
                case .dropRole(let role):
                    try await session.dropRole(role.role, in: role.db)
                    state.pickedRole = nil
                }
                await state.load(session, databases: databases)
                close()
            } catch {
                problem = error.localizedDescription
            }
            working = false
        }
    }
}
