import AppKit
import Databases
import StudioArt
import SwiftUI

/// A Redis's users as its ACL keeps them (Redis 6 and later), as the SQL and Mongo pages have theirs: who may sign in,
/// with which commands, keys and channels, and the commands ACL LOG kept as refused. A cluster's every node gets each
/// change, as each keeps its own users. Changes only where the connection isn't read-only.
@MainActor
@Observable
final class RedisUsersState {
    enum Part: String { case users, refused }

    var part = Part.users
    var filter = ""
    var picked: String?
    private(set) var acl: RedisACL?
    private(set) var error: String?
    private(set) var isLoading = false
    /// Changed since the users were last written to the ACL file or redis.conf.
    private(set) var unsaved = false
    var problem: String?

    func load(_ session: RedisSession) async {
        isLoading = true
        defer { isLoading = false }
        do {
            acl = try await session.acl()
            error = nil
        } catch is CancellationError {
        } catch {
            self.error = error.localizedDescription
        }
    }

    /// One ACL command to every node; a failure shows in an alert, and the users are read again.
    func change(_ session: RedisSession, _ arguments: [String]) {
        Task {
            do {
                try await session.aclChange(arguments)
                unsaved = true
            } catch {
                problem = error.localizedDescription
            }
            await load(session)
        }
    }

    func save(_ session: RedisSession) {
        Task {
            do {
                try await session.aclSave(toFile: !(acl?.aclFile.isEmpty ?? true))
                unsaved = false
            } catch where error.localizedDescription.contains("without a config file") {
                problem = String(localized: "This Redis runs without redis.conf or an ACL file, so there is nowhere to write its users: they live in memory until it restarts.")
            } catch {
                problem = error.localizedDescription
            }
        }
    }

    func clearLog(_ session: RedisSession) {
        Task {
            do { try await session.aclLogReset() } catch { problem = error.localizedDescription }
            await load(session)
        }
    }

    var shownUsers: [RedisACL.User] {
        let filter = filter.trimmingCharacters(in: .whitespaces).lowercased()
        return (acl?.users ?? []).filter { filter.isEmpty || $0.name.lowercased().contains(filter) }
    }

    var shownDenials: [RedisACL.Denial] {
        let filter = filter.trimmingCharacters(in: .whitespaces).lowercased()
        return (acl?.denials ?? []).filter { filter.isEmpty || [$0.user, $0.object, $0.client].contains { $0.lowercased().contains(filter) } }
    }
}

extension RedisACL.User.Reach {
    var title: LocalizedStringKey {
        switch self {
        case .nothing: "Nothing"
        case .reading: "Reads"
        case .some: "Some commands"
        case .mostly: "Almost everything"
        case .everything: "Everything"
        }
    }
}

struct RedisUsersPage: View {
    let browser: RedisBrowser
    let session: RedisSession
    @State private var state = RedisUsersState()
    @State private var sheet: RedisUsersSheet.Kind?

    private var writes: Bool { !browser.entry.readOnly }

    var body: some View {
        VStack(spacing: 0) {
            bar
            Rectangle().fill(StudioColor.hairline).frame(height: 1)
            if let error = state.error, state.acl == nil {
                ContentUnavailableView {
                    Label("The users can't be read", systemImage: "person.2.slash")
                } description: {
                    Text(verbatim: error)
                } actions: {
                    Button("Read Again") { Task { await state.load(session) } }
                }
            } else if state.part == .refused {
                denials
            } else {
                RememberedSplit(storageKey: "RedisUserShare", minLeading: 380, minTrailing: 320, defaultFraction: 0.5, hidesTrailing: picked == nil) {
                    VStack(spacing: 0) {
                        users
                        Rectangle().fill(StudioColor.hairline).frame(height: 1)
                        footer
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } trailing: {
                    if let picked, let acl = state.acl {
                        RedisUserView(user: picked, acl: acl, state: state, session: session, writes: writes, sheet: $sheet)
                            .id(picked.id)
                    } else {
                        Color.clear
                    }
                }
            }
        }
        .task {
            await state.load(session)
            #if DEBUG
            // `-StudioRedisUsers refused` opens the refused commands, `user:name` picks one, `new` opens New User.
            if let wanted = UserDefaults.standard.string(forKey: "StudioRedisUsers") {
                if wanted == "refused" { state.part = .refused }
                if wanted.hasPrefix("user:") { state.picked = String(wanted.dropFirst(5)) }
                if wanted == "new" { sheet = .newUser }
            }
            #endif
        }
        .alert("It didn't work", isPresented: Binding(get: { state.problem != nil }, set: { if !$0 { state.problem = nil } })) {
            Button("OK") { state.problem = nil }
        } message: {
            Text(verbatim: state.problem ?? "")
        }
        .sheet(item: $sheet) { kind in
            RedisUsersSheet(kind: kind, state: state, session: session) { sheet = nil }
        }
    }

    private var picked: RedisACL.User? { state.picked.flatMap { state.acl?.user($0) } }

    private var bar: some View {
        HStack(spacing: 8) {
            Picker("Show", selection: $state.part) {
                Text("Users").tag(RedisUsersState.Part.users)
                Text("Refused (\(state.acl?.denials.count ?? 0))").tag(RedisUsersState.Part.refused)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .fixedSize()
            if let signedIn = state.acl?.signedIn, !signedIn.isEmpty {
                Text("Signed in as \(signedIn)")
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .layoutPriority(1)
            }
            Spacer()
            if state.isLoading { ProgressView().controlSize(.mini) }
            TextField("Filter", text: $state.filter, prompt: Text("Filter"))
                .textFieldStyle(.roundedBorder)
                .frame(minWidth: 80, maxWidth: 160)
            Button { Task { await state.load(session) } } label: { Image(systemName: "arrow.clockwise") }
                .help("Read again")
                .accessibilityLabel("Read again")
            if writes {
                if state.part == .users {
                    Button(state.unsaved ? "Save Users" : "Saved", systemImage: "square.and.arrow.down") { state.save(session) }
                        .disabled(!state.unsaved)
                        .help(state.acl?.aclFile.isEmpty == false
                              ? "Writes the users to the ACL file (ACL SAVE), so they outlive a restart"
                              : "Writes the users into redis.conf (CONFIG REWRITE), so they outlive a restart")
                    Button("New User…", systemImage: "plus") { sheet = .newUser }
                } else {
                    Button("Clear", systemImage: "trash") { state.clearLog(session) }
                        .disabled(state.acl?.denials.isEmpty ?? true)
                        .help("Empties the log of refused commands (ACL LOG RESET)")
                }
            } else {
                Label("Read only", systemImage: "lock")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .help("The project's Redis server is read-only, so this page changes nothing either.")
            }
        }
        .font(.system(size: 12))
        .buttonStyle(.borderless)
        .controlSize(.small)
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
    }

    private var users: some View {
        Table(state.shownUsers, selection: $state.picked) {
            TableColumn("User") { user in
                HStack(spacing: 4) {
                    Text(verbatim: user.name).lineLimit(1)
                    if user.name == state.acl?.signedIn { Text("you").font(.caption2).foregroundStyle(.secondary) }
                    if !user.enabled { Text("off").font(.caption2).foregroundStyle(StudioColor.waiting).help("Off: it can't sign in") }
                }
            }
            .width(min: 90, ideal: 140)
            TableColumn("May") { user in
                Text(user.reach.title).foregroundStyle(user.reach == .everything ? StudioColor.waiting : .primary)
                    .help(Text(verbatim: user.commands))
            }
            .width(min: 80, ideal: 120)
            TableColumn("Password") { user in
                Group {
                    if user.noPassword {
                        Text("none needed").foregroundStyle(StudioColor.waiting)
                    } else if user.passwords == 0 {
                        Text("none set").foregroundStyle(.secondary)
                    } else {
                        Text("\(user.passwords) set").foregroundStyle(.secondary)
                    }
                }
                .help(user.noPassword ? "Anyone may sign in as it, with any password or none" : "")
            }
            .width(min: 70, ideal: 90)
            TableColumn("Keys") { user in
                Text(verbatim: user.keys.isEmpty ? "—" : user.keys).font(.system(size: 11, design: .monospaced)).lineLimit(1).help(user.keys)
            }
            .width(min: 60, ideal: 120)
            TableColumn("Channels") { user in
                Text(verbatim: user.channels.isEmpty ? "—" : user.channels).font(.system(size: 11, design: .monospaced)).lineLimit(1)
            }
            .width(min: 60, ideal: 90)
        }
        .contextMenu(forSelectionType: String.self) { names in
            if let name = names.first {
                Button("Copy Name") { copy(name) }
                if writes, name != "default", name != state.acl?.signedIn {
                    Divider()
                    Button("Delete User…") { sheet = .delete(name) }
                }
            }
        }
        .overlay {
            if state.acl == nil {
                ProgressView()
            } else if state.shownUsers.isEmpty {
                Text("Nothing matches.").foregroundStyle(.secondary)
            }
        }
    }

    private var footer: some View {
        HStack {
            Text("\(state.shownUsers.count) of \(state.acl?.users.count ?? 0) users")
            Spacer()
            if let file = state.acl?.aclFile {
                Text(file.isEmpty ? "Kept in redis.conf or in memory" : "ACL file: \(file)")
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
        }
        .font(.caption)
        .foregroundStyle(.secondary)
        .padding(.horizontal, 10)
        .padding(.vertical, 5)
    }

    private var denials: some View {
        Table(state.shownDenials) {
            TableColumn("When") { denial in
                Text(Date(timeIntervalSinceNow: -denial.age), format: .relative(presentation: .named)).foregroundStyle(.secondary)
            }
            .width(min: 70, ideal: 100)
            TableColumn("User") { denial in Text(verbatim: denial.user) }
                .width(min: 60, ideal: 100)
            TableColumn("Refused") { denial in
                Text(verbatim: reason(denial)).lineLimit(1)
            }
            .width(min: 60, ideal: 90)
            TableColumn("What") { denial in
                Text(verbatim: denial.object).font(.system(size: 11, design: .monospaced)).lineLimit(1).help(denial.object)
            }
            .width(min: 80, ideal: 160)
            TableColumn("Client") { denial in Text(verbatim: denial.client).foregroundStyle(.secondary) }
                .width(min: 80, ideal: 130)
            TableColumn("Times") { denial in Text(verbatim: "\(denial.count)").monospacedDigit() }
                .width(min: 40, ideal: 50)
        }
        .overlay {
            if state.acl != nil, state.shownDenials.isEmpty {
                Text(state.filter.isEmpty ? "Nothing refused: ACL LOG keeps commands, keys and channels a user wasn't let at, and failed sign-ins." : "Nothing matches.")
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .padding(30)
            }
        }
    }

    private func reason(_ denial: RedisACL.Denial) -> String {
        switch denial.reason {
        case "command": String(localized: "command")
        case "key": String(localized: "key")
        case "channel": String(localized: "channel")
        case "auth": String(localized: "sign-in")
        default: denial.reason
        }
    }

    private func copy(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }
}

// MARK: User

/// A user beside the table: on or off, its password, its rules to edit, and its further selectors.
private struct RedisUserView: View {
    let user: RedisACL.User
    let acl: RedisACL
    let state: RedisUsersState
    let session: RedisSession
    let writes: Bool
    @Binding var sheet: RedisUsersSheet.Kind?
    @State private var commands = ""
    @State private var keys = ""
    @State private var channels = ""

    private var isSelf: Bool { user.name == acl.signedIn }
    private var edited: Bool { commands != user.commands || keys != user.keys || channels != user.channels }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                HStack {
                    Image(systemName: "person.crop.circle").font(.title2).foregroundStyle(.secondary)
                    VStack(alignment: .leading) {
                        Text(verbatim: user.name).font(.headline)
                        Text(user.reach.title).font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer()
                    if writes, user.name != "default", !isSelf {
                        Button("Delete User…", role: .destructive) { sheet = .delete(user.name) }
                    }
                }
                section("Signing In") {
                    Toggle("On: it may sign in", isOn: Binding(get: { user.enabled }, set: { state.change(session, RedisACLCommands.enable(user.name, $0)) }))
                        .disabled(!writes || isSelf)
                        .help(isSelf ? "You are signed in as this user" : "")
                    HStack {
                        if user.noPassword {
                            Label("No password needed: anyone may sign in as it", systemImage: "exclamationmark.triangle")
                                .foregroundStyle(StudioColor.waiting)
                        } else {
                            Text(user.passwords == 0 ? "No password set: nobody can sign in as it"
                                 : user.passwords == 1 ? "One password, kept as a hash" : "\(user.passwords) passwords, kept as hashes")
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        if writes {
                            Button("Set Password…") { sheet = .password(user.name) }
                        }
                    }
                }
                section("Rules") {
                    rulesField("Commands", text: $commands, prompt: "+@read +@connection -@dangerous",
                               help: "+@category or +command lets in, -… keeps out; ACL CAT lists the categories")
                    rulesField("Keys", text: $keys, prompt: "~cache:* %R~reports:*", help: "~pattern for any access, \("%R~") to read only, \("%W~") to write only")
                    rulesField("Channels", text: $channels, prompt: "&notifications:*", help: "&pattern for the Pub/Sub channels it may use")
                    if writes {
                        HStack {
                            Spacer()
                            Button("Revert") { read() }.disabled(!edited)
                            Button("Apply") {
                                state.change(session, RedisACLCommands.rules(user.name, commands: commands, keys: keys, channels: channels))
                            }
                            .disabled(!edited)
                            .keyboardShortcut(.defaultAction)
                        }
                    }
                    if !acl.categories.isEmpty {
                        DisclosureGroup("Categories") {
                            Text(verbatim: acl.categories.map { "@" + $0 }.joined(separator: "  "))
                                .font(.system(size: 11, design: .monospaced))
                                .foregroundStyle(.secondary)
                                .textSelection(.enabled)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        .font(.caption)
                    }
                }
                if !user.selectors.isEmpty {
                    section("Selectors") {
                        Text("Further sets of rules (Redis 7): a command is let in when any of them allows it.")
                            .font(.caption).foregroundStyle(.secondary)
                        ForEach(user.selectors, id: \.self) { selector in
                            Text(verbatim: selector).font(.system(size: 11, design: .monospaced)).textSelection(.enabled)
                        }
                    }
                }
            }
            .padding(14)
        }
        .onAppear(perform: read)
        .onChange(of: user) { read() }
    }

    private func read() {
        commands = user.commands
        keys = user.keys
        channels = user.channels
    }

    private func rulesField(_ title: LocalizedStringKey, text: Binding<String>, prompt: String, help: LocalizedStringKey) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(title).font(.caption).foregroundStyle(.secondary)
            TextField(title, text: text, prompt: Text(verbatim: prompt), axis: .vertical)
                .textFieldStyle(.roundedBorder)
                .font(.system(size: 12, design: .monospaced))
                .labelsHidden()
                .disabled(!writes)
                .help(help)
        }
    }

    private func section<Content: View>(_ title: LocalizedStringKey, @ViewBuilder _ content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title).font(.subheadline.weight(.semibold))
            content()
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

// MARK: Sheets

struct RedisUsersSheet: View {
    enum Kind: Identifiable {
        case newUser, password(String), delete(String)

        var id: String {
            switch self {
            case .newUser: "new"
            case .password(let name): "password " + name
            case .delete(let name): "delete " + name
            }
        }
    }

    let kind: Kind
    let state: RedisUsersState
    let session: RedisSession
    let done: () -> Void
    @State private var name = ""
    @State private var password = ""
    @State private var template = RedisACLCommands.Template.readOnly
    @State private var noPassword = false

    var body: some View {
        VStack(spacing: 0) {
            Form {
                switch kind {
                case .newUser:
                    Section {
                        TextField("Name", text: $name, prompt: Text(verbatim: "reports"))
                        SecureField("Password", text: $password)
                        Picker("May", selection: $template) {
                            Text("Read keys").tag(RedisACLCommands.Template.readOnly)
                            Text("Read and write, nothing dangerous").tag(RedisACLCommands.Template.readWrite)
                            Text("Everything").tag(RedisACLCommands.Template.everything)
                            Text("Nothing yet").tag(RedisACLCommands.Template.nothing)
                        }
                    } header: {
                        Text("New User")
                    } footer: {
                        Text(password.isEmpty ? "Without a password anyone may sign in as it." : "Its rules can be changed once it is made.")
                    }
                case .password(let user):
                    Section {
                        Toggle("No password needed", isOn: $noPassword)
                        if !noPassword { SecureField("New password", text: $password) }
                    } header: {
                        Text("Password of \(user)")
                    } footer: {
                        Text(noPassword ? "Anyone may sign in as it, with any password or none." : "It replaces every password the user had.")
                    }
                case .delete(let user):
                    Section {
                        Text("Delete the user “\(user)”? Clients signed in as it are disconnected.")
                    }
                }
            }
            .formStyle(.grouped)
            Divider()
            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { done() }
                    .keyboardShortcut(.cancelAction)
                switch kind {
                case .newUser:
                    Button("Create") {
                        state.change(session, RedisACLCommands.create(name.trimmingCharacters(in: .whitespaces), password: password, template: template))
                        state.picked = name.trimmingCharacters(in: .whitespaces)
                        done()
                    }
                    .keyboardShortcut(.defaultAction)
                    .disabled(!validName || state.acl?.user(name.trimmingCharacters(in: .whitespaces)) != nil)
                case .password(let user):
                    Button("Set") {
                        state.change(session, noPassword ? RedisACLCommands.noPassword(user) : RedisACLCommands.password(user, password))
                        done()
                    }
                    .keyboardShortcut(.defaultAction)
                    .disabled(!noPassword && password.isEmpty)
                case .delete(let user):
                    Button("Delete", role: .destructive) {
                        state.change(session, RedisACLCommands.delete(user))
                        if state.picked == user { state.picked = nil }
                        done()
                    }
                    .keyboardShortcut(.defaultAction)
                }
            }
            .padding(16)
        }
        .frame(width: 440)
        .fixedSize(horizontal: false, vertical: true)
    }

    /// A name Redis takes: no spaces.
    private var validName: Bool {
        let trimmed = name.trimmingCharacters(in: .whitespaces)
        return !trimmed.isEmpty && !trimmed.contains(where: \.isWhitespace)
    }
}
