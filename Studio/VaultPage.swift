import AppKit
import Observation
import StudioArt
import SwiftUI
import Vault

/// One Vault of the project, reached as its MCP server is: signed in with the settings' token or the one saved when
/// the user signed in here (OIDC in the browser, or a token typed in), its KV mounts, and each mount's place.
@MainActor
@Observable
final class VaultBrowser {
    enum State: Equatable { case connecting, signedOut(String?), signingIn, connected, failed(String) }

    let entry: ProjectMCP.VaultEntry
    let client: VaultClient
    private(set) var state = State.connecting
    private(set) var info: VaultTokenInfo?
    private(set) var mounts: [VaultMount] = []
    private var opened: [String: VaultMountState] = [:]
    private var signingIn: Task<Void, Never>?
    private var renewing: Task<Void, Never>?
    /// Called once signing in has listed the mounts, so the page moves from the sign-in row to one.
    var signedIn: (@MainActor () -> Void)?

    init(_ entry: ProjectMCP.VaultEntry) {
        self.entry = entry
        client = VaultClient(entry.connection)
    }

    var name: String { entry.name }
    var connection: VaultConnection { entry.connection }
    var writes: Bool { connection.allowsWrites }
    /// The token is the settings' VAULT_TOKEN: signing out here wouldn't stop the server using it.
    var tokenFromSettings: Bool { connection.token?.isEmpty == false }

    /// The server's host, for the sidebar.
    var place: String { URL(string: connection.address)?.host() ?? connection.address }

    func connect() async {
        guard await client.hasToken else {
            state = .signedOut(nil)
            return
        }
        state = .connecting
        do {
            let info: VaultTokenInfo
            do {
                info = try await client.tokenInfo()
            } catch let error as VaultError where error.isPermissionDenied {
                // Every token may look itself up: a 403 here is a token Vault doesn't know any more.
                throw VaultError(401, error.messages)
            }
            mounts = try await client.mounts()
            self.info = info
            state = .connected
            keepRenewed(info)
        } catch let error as VaultError where error.isSignedOut {
            mounts = []
            state = .signedOut(error.localizedDescription)
        } catch {
            state = .failed(error.localizedDescription)
        }
    }

    func reload() async {
        opened = [:]
        await connect()
    }

    /// OIDC opens the provider's page in the browser and waits for its answer on localhost:8250, as `vault login
    /// -method=oidc` does; a token server asks for the token.
    func signIn() {
        switch connection.auth {
        case .oidc(let mount, let role):
            state = .signingIn
            let client = client
            signingIn = Task {
                do {
                    let token = try await VaultOIDC.signIn(client, mount: mount, role: role) { url in
                        Task { @MainActor in NSWorkspace.shared.open(url) }
                    }
                    await client.use(token)
                    await connect()
                    if state == .connected { finishSignIn(token) }
                } catch is CancellationError {
                    state = .signedOut(nil)
                } catch {
                    state = .signedOut(error.localizedDescription)
                }
            }
        case .token:
            guard let token = Self.askForToken(address: connection.address), !token.isEmpty else { return }
            Task {
                await client.use(token)
                await connect()
                if state == .connected { finishSignIn(token) }
            }
        }
    }

    private func finishSignIn(_ token: String) {
        do { try connection.saveToken(token) }
        catch { NSApp.presentError(error) }
        signedIn?()
    }

    func cancelSignIn() {
        signingIn?.cancel()
        signingIn = nil
        state = .signedOut(nil)
    }

    /// A token got by signing in is revoked on the server; one typed in is only forgotten, as it may be used elsewhere.
    func signOut() async {
        renewing?.cancel()
        if case .oidc = connection.auth { try? await client.revoke() }
        try? connection.forgetToken()
        await client.use(nil)
        mounts = []
        opened = [:]
        info = nil
        state = .signedOut(nil)
    }

    func renew() async {
        do {
            try await client.renew()
            info = try await client.tokenInfo()
        } catch {
            state = .failed(error.localizedDescription)
        }
    }

    /// A renewable token is renewed at half its time left, so the page and the agents stay signed in.
    private func keepRenewed(_ info: VaultTokenInfo) {
        renewing?.cancel()
        guard info.renewable, info.ttl > 0 else { return }
        renewing = Task { [weak self] in
            try? await Task.sleep(for: .seconds(max(info.ttl / 2, 30)))
            guard !Task.isCancelled, let self else { return }
            await renew()
            if let info = self.info { keepRenewed(info) }
        }
    }

    func state(of mount: VaultMount) -> VaultMountState {
        if let state = opened[mount.path] { return state }
        let state = VaultMountState(browser: self, mount: mount)
        opened[mount.path] = state
        return state
    }

    private static func askForToken(address: String) -> String? {
        let alert = NSAlert()
        alert.messageText = String(localized: "Sign In to Vault")
        alert.informativeText = String(localized: "A token for \(address). It is kept in the Keychain, and the project's Vault MCP server uses it too.")
        alert.addButton(withTitle: String(localized: "Sign In"))
        alert.addButton(withTitle: String(localized: "Cancel"))
        let field = NSSecureTextField(string: "")
        field.placeholderString = String(localized: "Token")
        field.frame = NSRect(x: 0, y: 0, width: 360, height: 24)
        alert.accessoryView = field
        alert.window.initialFirstResponder = field
        return alert.runModal() == .alertFirstButtonReturn ? field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines) : nil
    }
}

/// Where the user is in a KV mount — a folder — and the secret picked there, its values hidden until asked for.
@MainActor
@Observable
final class VaultMountState {
    struct Detail {
        let path: String
        var secret: VaultSecret?
        var metadata: VaultMetadata?
        /// The version shown; nil for the current one.
        var version: Int?
        /// What the token may do: "read", "create", "update", "delete" on the data; "deleteAll", "undelete", "destroy".
        var may: Set<String> = []
        var revealed: Set<String> = []
        var loaded = false
        var note: String?

        var shownVersion: Int? { version ?? secret?.version ?? metadata?.currentVersion }
        var isCurrent: Bool { version == nil || version == metadata?.currentVersion }
    }

    let browser: VaultBrowser
    let mount: VaultMount
    private(set) var folder = ""
    private(set) var keys: [String] = []
    private(set) var isLoading = false
    private(set) var error: String?
    var filter = ""
    var picked: String?
    private(set) var detail: Detail?
    var problem: String?
    private(set) var busy: String?
    private var started = false
    private var reading: Task<Void, Never>?
    /// What was copied last, so the clipboard is cleared a minute later only if it still holds it.
    private var copied: Int?

    init(browser: VaultBrowser, mount: VaultMount) {
        self.browser = browser
        self.mount = mount
    }

    private var client: VaultClient { browser.client }
    var writes: Bool { browser.writes }

    var shown: [String] {
        let filter = filter.trimmingCharacters(in: .whitespaces)
        return filter.isEmpty ? keys : keys.filter { $0.localizedCaseInsensitiveContains(filter) }
    }

    var crumbs: [(name: String, folder: String)] {
        var built = ""
        return folder.split(separator: "/").map { part in
            built += part + "/"
            return (String(part), built)
        }
    }

    /// A secret to show once the mount is read: one another page sent the user to.
    private var waiting: String?

    func start() async {
        guard !started else { return }
        started = true
        #if DEBUG
        // `-StudioVaultPick folder/secret` opens the secret's folder and shows it, for screenshots.
        if waiting == nil { waiting = UserDefaults.standard.string(forKey: "StudioVaultPick") }
        #endif
        if let path = waiting {
            waiting = nil
            await reveal(path)
        } else {
            await open("")
        }
    }

    /// Opens the secret's folder and shows it — or the folder, for a path ending in "/".
    func reveal(_ path: String) async {
        guard started else {
            waiting = path
            return
        }
        let folder = path.split(separator: "/", omittingEmptySubsequences: true).dropLast(path.hasSuffix("/") ? 0 : 1).map { $0 + "/" }.joined()
        await open(folder)
        guard !path.hasSuffix("/") else { return }
        let key = String(path.dropFirst(folder.count))
        picked = key
        show(key)
    }

    /// The folder asked for last: an answer for an earlier one that comes after it is dropped.
    private var opening = 0

    func open(_ folder: String) async {
        opening += 1
        let ticket = opening
        isLoading = true
        defer { if ticket == opening { isLoading = false } }
        do {
            let keys = try await client.list(mount, folder)
            guard ticket == opening else { return }
            self.keys = keys
            self.folder = folder
            picked = nil
            detail = nil
            filter = ""
            error = nil
        } catch {
            if ticket == opening { self.error = error.localizedDescription }
        }
    }

    func reload() async {
        let picked = picked
        await open(folder)
        if let picked, keys.contains(picked) {
            self.picked = picked
            show(picked)
        }
    }

    func up() async {
        var parts = folder.split(separator: "/")
        guard !parts.isEmpty else { return }
        parts.removeLast()
        await open(parts.isEmpty ? "" : parts.joined(separator: "/") + "/")
    }

    func activate(_ key: String) async {
        if key.hasSuffix("/") {
            await open(folder + key)
        } else {
            show(key)
        }
    }

    /// The secret: its metadata and versions, what the token may do with it, and its fields (hidden until shown).
    func show(_ key: String?, version: Int? = nil) {
        reading?.cancel()
        guard let key, !key.hasSuffix("/") else {
            detail = nil
            return
        }
        let path = folder + key
        let kept = detail?.path == path ? detail?.revealed ?? [] : []
        detail = Detail(path: path, version: version, revealed: kept)
        let client = client
        let mount = mount
        reading = Task {
            do {
                let metadata = try await client.metadata(mount, path)
                let paths = Self.capabilityPaths(mount, path)
                let capabilities = (try? await client.capabilities(Array(paths.values))) ?? [:]
                var may: Set<String> = []
                for (name, apiPath) in paths {
                    let granted = Set(capabilities[apiPath] ?? [])
                    if granted.contains("root") || granted.contains("sudo") && !granted.contains("deny") {
                        may.formUnion(["read", "create", "update", "delete", "deleteAll", "undelete", "destroy"])
                    } else if name == "data" {
                        may.formUnion(granted)
                    } else if name == "metadata", granted.contains("delete") {
                        may.insert("deleteAll")
                    } else if granted.contains("update") || granted.contains("create") {
                        may.insert(name)
                    }
                }
                let secret = may.contains("read") ? try await client.read(mount, path, version: version) : nil
                guard !Task.isCancelled else { return }
                detail?.metadata = metadata
                detail?.secret = secret
                detail?.may = may
                detail?.loaded = true
                if !may.contains("read") {
                    detail?.note = String(localized: "The token may not read this secret's values.")
                } else if let secret, secret.destroyed {
                    detail?.note = String(localized: "This version was destroyed: its values are gone for good.")
                } else if let secret, secret.deleted != nil {
                    detail?.note = String(localized: "This version is deleted. Undelete brings its values back.")
                }
            } catch {
                if !Task.isCancelled {
                    detail?.loaded = true
                    detail?.note = error.localizedDescription
                }
            }
        }
    }

    /// The API paths whose rights decide the buttons.
    private static func capabilityPaths(_ mount: VaultMount, _ path: String) -> [String: String] {
        let data = VaultClient.dataPath(mount, path)
        guard mount.version == 2 else { return ["data": data] }
        let base = mount.name
        return ["data": data, "metadata": "\(base)/metadata/\(path)", "undelete": "\(base)/undelete/\(path)", "destroy": "\(base)/destroy/\(path)"]
    }

    func reveal(_ key: String, _ shown: Bool) {
        if shown { detail?.revealed.insert(key) } else { detail?.revealed.remove(key) }
    }

    func revealAll(_ shown: Bool) {
        detail?.revealed = shown ? Set(detail?.secret?.fields?.map(\.key) ?? []) : []
    }

    /// Copies a value, and takes it off the clipboard a minute later unless something else was copied since.
    func copy(_ value: String) {
        let board = NSPasteboard.general
        board.clearContents()
        board.setString(value, forType: .string)
        // Clipboard managers are asked not to keep it.
        board.setString("", forType: NSPasteboard.PasteboardType("org.nspasteboard.ConcealedType"))
        let count = board.changeCount
        copied = count
        Task {
            try? await Task.sleep(for: .seconds(60))
            if NSPasteboard.general.changeCount == count {
                NSPasteboard.general.clearContents()
            }
        }
    }

    func copyPath(_ path: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(mount.name + "/" + path, forType: .string)
    }

    /// Writes the fields as a new version, only if the version the user started from is still the current one.
    func save(_ path: String, _ fields: [VaultField], from version: Int?) async throws {
        try await client.write(mount, path, fields, cas: mount.version == 2 ? version ?? 0 : nil)
        let folder = path.split(separator: "/").dropLast().map { $0 + "/" }.joined()
        await open(folder)
        let key = String(path.dropFirst(folder.count))
        picked = key
        show(key)
    }

    /// The fields of an old version written again as the newest.
    func rollBack(to version: Int) async {
        guard let detail, let current = detail.metadata?.currentVersion else { return }
        await change(String(localized: "Rolling back…")) { state in
            guard let fields = try await state.client.read(state.mount, detail.path, version: version)?.fields else {
                throw VaultError.message(String(localized: "Version \(version) has no values to bring back."))
            }
            try await state.client.write(state.mount, detail.path, fields, cas: current)
        }
        if let key = picked { show(key) }
    }

    func change(_ change: VaultClient.VersionChange, version: Int) async {
        guard let detail else { return }
        await self.change(nil) { state in try await state.client.change(change, state.mount, detail.path, versions: [version]) }
        if let key = picked { show(key, version: detail.version) }
    }

    func deleteAll() async {
        guard let detail else { return }
        await change(String(localized: "Deleting…")) { state in try await state.client.deleteAll(state.mount, detail.path) }
        await open(folder)
    }

    private func change(_ doing: String?, _ work: (VaultMountState) async throws -> Void) async {
        busy = doing
        defer { busy = nil }
        do {
            try await work(self)
        } catch {
            problem = error.localizedDescription
        }
    }
}

// MARK: Sidebar

/// A Vault in the sidebar: its KV mounts, or the way to sign in.
struct VaultSidebarSection: View {
    let browser: VaultBrowser
    private var expanded: Binding<Bool> { NavigatorFolding.shared.binding("db", browser.name) }

    var body: some View {
        DisclosureGroup(isExpanded: expanded) {
            switch browser.state {
            case .connecting:
                HStack(spacing: 6) {
                    ProgressView().controlSize(.mini)
                    Text("Connecting…").foregroundStyle(.secondary)
                }
            case .signedOut, .signingIn:
                Label(browser.state == .signingIn ? "Signing In…" : "Sign In…", systemImage: "person.badge.key")
                    .tag(DatabaseItem.vault(connection: browser.name, mount: ""))
            case .failed:
                EmptyView()
            case .connected:
                if browser.mounts.isEmpty {
                    Text("No secrets engines").foregroundStyle(.secondary)
                        .help("The token may not see any KV mount.")
                }
                ForEach(browser.mounts) { mount in
                    Label { Text(verbatim: mount.name) } icon: { Image(systemName: "key.horizontal") }
                        .help(mount.description.isEmpty ? Text(verbatim: "KV \(mount.version)") : Text(verbatim: "\(mount.description) · KV \(mount.version)"))
                        .tag(DatabaseItem.vault(connection: browser.name, mount: mount.path))
                }
            }
        } label: {
            ConnectionHeader(icon: "lock.shield", name: browser.name, details: ["Vault", browser.place, browser.info?.displayName],
                             status: {
                                 switch browser.state {
                                 case .connecting: .connecting
                                 case .signedOut: .signedOut
                                 case .signingIn: .connecting
                                 case .connected: .connected
                                 case .failed(let message): .failed(message)
                                 }
                             }(), isExpanded: expanded) {
                Task { await browser.reload() }
            }
            .foldsWithTree(expanded)
        }
    }
}

// MARK: Signing in

/// A Vault not signed in: how it is signed in to, and the button.
struct VaultSignInPage: View {
    let browser: VaultBrowser

    var body: some View {
        VStack(spacing: 12) {
            Image(systemName: "lock.shield").font(.system(size: 40)).foregroundStyle(.secondary)
            Text(verbatim: browser.name).font(.title3.weight(.semibold))
            Text(verbatim: browser.connection.address + (browser.connection.namespace.map { " · " + $0 } ?? ""))
                .foregroundStyle(.secondary)
                .textSelection(.enabled)
            switch browser.state {
            case .signingIn:
                ProgressView().controlSize(.small)
                Text("Finish signing in in the browser. AI Studio waits for its answer on localhost:8250.")
                    .multilineTextAlignment(.center)
                    .foregroundStyle(.secondary)
                Button("Cancel") { browser.cancelSignIn() }
            case .signedOut(let reason):
                if let reason {
                    Label { Text(verbatim: reason).textSelection(.enabled) } icon: { Image(systemName: "exclamationmark.triangle.fill") }
                        .foregroundStyle(StudioColor.failure)
                }
                Text(explanation).multilineTextAlignment(.center).foregroundStyle(.secondary)
                Button("Sign In…") { browser.signIn() }
                    .buttonStyle(.glassProminent)
                    .disabled(missingRole)
                if browser.tokenFromSettings {
                    Text("The server's settings give a token (VAULT_TOKEN), and it comes back next time: change it there.")
                        .font(.caption).foregroundStyle(.secondary).multilineTextAlignment(.center)
                }
                if missingRole {
                    Text("The server's settings name no OIDC role: set VAULT_OIDC_ROLE.").font(.caption).foregroundStyle(.secondary)
                }
            case .connecting:
                ProgressView().controlSize(.small)
            case .failed(let message):
                SQLProblem(text: message)
                Button("Connect Again") { Task { await browser.reload() } }
            case .connected:
                Text("Pick a secrets engine on the left.").foregroundStyle(.secondary)
            }
        }
        .frame(maxWidth: 420)
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var missingRole: Bool {
        if case .oidc(_, let role) = browser.connection.auth { role.isEmpty } else { false }
    }

    private var explanation: String {
        switch browser.connection.auth {
        case .oidc(let mount, let role):
            String(localized: "Signing in opens the provider's page in the browser, as vault login -method=oidc does (\(mount), role \(role)). The token is kept in the Keychain; the agents' Vault server uses it too, and never tells them values.")
        case .token:
            String(localized: "Signing in takes a Vault token. It is kept in the Keychain; the agents' Vault server uses it too, and never tells them values.")
        }
    }
}

// MARK: Mount

/// A KV mount: the path bar, the folder's keys, and the picked secret on the right.
struct VaultMountPage: View {
    @Bindable var state: VaultMountState
    @State private var editing: VaultSecretEditor.Draft?

    var body: some View {
        VStack(spacing: 0) {
            pathBar
            Rectangle().fill(StudioColor.hairline).frame(height: 1)
            if let error = state.error {
                SQLProblem(text: error)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            } else {
                RememberedSplit(storageKey: "VaultDetailsShare", minLeading: 260, minTrailing: 360, defaultFraction: 0.6, hidesTrailing: state.detail == nil) {
                    VStack(spacing: 0) {
                        list
                        Rectangle().fill(StudioColor.hairline).frame(height: 1)
                        footer
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } trailing: {
                    if let detail = state.detail {
                        VaultSecretView(state: state, detail: detail) { editing = $0 }
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                    } else {
                        Color.clear
                    }
                }
            }
        }
        .task {
            await state.start()
            #if DEBUG
            // `-StudioVaultEdit new|current` opens the editor, for screenshots.
            switch UserDefaults.standard.string(forKey: "StudioVaultEdit") {
            case "new": editing = .init(folder: state.folder)
            case "current":
                try? await Task.sleep(for: .seconds(1))
                if let detail = state.detail { editing = .init(detail) }
            default: break
            }
            #endif
        }
        .sheet(item: $editing) { draft in
            VaultSecretEditor(state: state, draft: draft)
        }
        .alert("It didn't work", isPresented: Binding(get: { state.problem != nil }, set: { if !$0 { state.problem = nil } })) {
            Button("OK") { state.problem = nil }
        } message: {
            Text(verbatim: state.problem ?? "")
        }
    }

    private var pathBar: some View {
        HStack(spacing: 6) {
            Button { Task { await state.up() } } label: { Image(systemName: "arrow.up") }
                .help("Up a folder")
                .accessibilityLabel("Up a folder")
                .disabled(state.folder.isEmpty)
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 2) {
                    Button { Task { await state.open("") } } label: {
                        Label { Text(verbatim: state.mount.name) } icon: { Image(systemName: "key.horizontal") }
                    }
                    ForEach(state.crumbs, id: \.folder) { crumb in
                        Image(systemName: "chevron.right").font(.caption2).foregroundStyle(.tertiary)
                        Button { Task { await state.open(crumb.folder) } } label: { Text(verbatim: crumb.name) }
                    }
                }
                .font(.callout)
            }
            TextField("Filter", text: $state.filter, prompt: Text("Filter"))
                .textFieldStyle(.roundedBorder)
                .frame(width: 160)
            if state.isLoading || state.busy != nil {
                ProgressView().controlSize(.mini)
                if let busy = state.busy { Text(verbatim: busy).font(.caption).foregroundStyle(.secondary) }
            }
            Button { Task { await state.reload() } } label: { Image(systemName: "arrow.clockwise") }
                .help("Read again")
                .accessibilityLabel("Read again")
            if state.writes {
                Divider().frame(height: 16)
                Button { editing = .init(folder: state.folder) } label: { Image(systemName: "plus") }
                    .help("New Secret…")
                    .accessibilityLabel("New Secret…")
            } else {
                ReadOnlyBadge(help: "The project's Vault server doesn't allow writes (VAULT_ALLOW_WRITES), so this page doesn't write either.")
            }
            Divider().frame(height: 16)
            tokenMenu
        }
        .buttonStyle(.borderless)
        .controlSize(.small)
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
    }

    /// Who the page is signed in as, renewing and signing out.
    private var tokenMenu: some View {
        let browser = state.browser
        return Menu {
            if let info = browser.info {
                Text(verbatim: info.displayName.isEmpty ? String(localized: "Token") : info.displayName)
                if !info.policies.isEmpty { Text("Policies: \(info.policies.joined(separator: ", "))") }
                if let expires = info.expires {
                    Text("Expires \(expires.formatted(date: .abbreviated, time: .shortened))")
                } else {
                    Text("Doesn't expire")
                }
                Divider()
                Button("Renew") { Task { await browser.renew() } }
                    .disabled(!info.renewable)
            }
            Button("Sign Out") { Task { await browser.signOut() } }
                .disabled(browser.tokenFromSettings)
            if browser.tokenFromSettings {
                Text("The token comes from the server's settings (VAULT_TOKEN).")
            }
        } label: {
            Image(systemName: "person.crop.circle")
        }
        .menuIndicator(.hidden)
        .fixedSize()
        .help(Text(verbatim: browser.info?.displayName ?? ""))
        .accessibilityLabel("Token")
    }

    private var list: some View {
        List(state.shown, id: \.self, selection: $state.picked) { key in
            Label {
                Text(verbatim: key.hasSuffix("/") ? String(key.dropLast()) : key)
            } icon: {
                Image(systemName: key.hasSuffix("/") ? "folder.fill" : "key")
                    .foregroundStyle(key.hasSuffix("/") ? StudioColor.accent : .secondary)
            }
        }
        .onChange(of: state.picked) { _, picked in
            guard let picked else {
                state.show(nil)
                return
            }
            if picked.hasSuffix("/") {
                Task { await state.activate(picked) }
            } else if state.folder + picked != state.detail?.path {
                state.show(picked)
            }
        }
        .contextMenu(forSelectionType: String.self) { keys in
            if let key = keys.first {
                Button(key.hasSuffix("/") ? "Open" : "Show") { Task { await state.activate(key) } }
                Button("Copy Path") { state.copyPath(state.folder + key) }
            }
        }
        .overlay {
            if state.keys.isEmpty, !state.isLoading {
                Text(state.folder.isEmpty ? "No secrets here yet." : "The folder is empty.")
                    .foregroundStyle(.secondary)
            }
        }
    }

    private var footer: some View {
        HStack {
            Text("\(state.keys.count) shown")
            Spacer()
            Text(verbatim: "KV \(state.mount.version)")
        }
        .font(.caption)
        .foregroundStyle(.secondary)
        .padding(.horizontal, 8)
        .frame(height: 22)
    }
}

// MARK: Secret

/// The picked secret: its fields hidden behind dots, its versions, metadata, and what the token may do with it.
private struct VaultSecretView: View {
    let state: VaultMountState
    let detail: VaultMountState.Detail
    let edit: (VaultSecretEditor.Draft) -> Void
    @State private var asking: Question?

    enum Question: Identifiable {
        case destroy(Int), deleteAll
        var id: String { if case .destroy(let version) = self { "destroy \(version)" } else { "all" } }
    }

    private var fields: [VaultField] { detail.secret?.fields ?? [] }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
            Rectangle().fill(StudioColor.hairline).frame(height: 1)
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    if !detail.loaded {
                        ProgressView().controlSize(.small).frame(maxWidth: .infinity)
                    }
                    if let note = detail.note {
                        Label { Text(verbatim: note).textSelection(.enabled) } icon: { Image(systemName: "info.circle") }
                            .font(.callout)
                            .foregroundStyle(.secondary)
                    }
                    if !fields.isEmpty { fieldsGrid }
                    if let metadata = detail.metadata { versions(metadata) }
                    if let metadata = detail.metadata { about(metadata) }
                }
                .padding(12)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .confirmationDialog(questionTitle, isPresented: Binding(get: { asking != nil }, set: { if !$0 { asking = nil } })) {
            switch asking {
            case .destroy(let version):
                Button("Destroy Version \(version)", role: .destructive) { Task { await state.change(.destroy, version: version) } }
            case .deleteAll:
                Button("Delete All Versions", role: .destructive) { Task { await state.deleteAll() } }
            case nil:
                EmptyView()
            }
        } message: {
            switch asking {
            case .destroy: Text("The version's values are removed from Vault for good; it can't be undeleted.")
            case .deleteAll: Text("Every version and the metadata of \(detail.path) are removed for good. Kubernetes secrets synced from it stop updating.")
            case nil: EmptyView()
            }
        }
    }

    private var questionTitle: String {
        switch asking {
        case .destroy(let version): String(localized: "Destroy version \(version) of “\(detail.path)”?")
        case .deleteAll: String(localized: "Delete “\(detail.path)” with all its versions?")
        case nil: ""
        }
    }

    private var header: some View {
        HStack(spacing: 8) {
            Image(systemName: "key").foregroundStyle(.secondary)
            Text(verbatim: detail.path)
                .font(.headline)
                .lineLimit(1)
                .truncationMode(.middle)
                .textSelection(.enabled)
            if let version = detail.shownVersion, state.mount.version == 2 {
                Text(detail.isCurrent ? "v\(version), current" : "v\(version)")
                    .font(.caption)
                    .foregroundStyle(detail.isCurrent ? AnyShapeStyle(.secondary) : AnyShapeStyle(StudioColor.failure))
            }
            Spacer()
            if state.writes {
                Button {
                    edit(.init(detail))
                } label: { Image(systemName: "pencil") }
                    .help(editHelp)
                    .accessibilityLabel("Edit…")
                    .disabled(!canEdit)
            }
            Button { state.copyPath(detail.path) } label: { Image(systemName: "doc.on.doc") }
                .help("Copy Path")
                .accessibilityLabel("Copy Path")
            Button { state.picked = nil } label: { Image(systemName: "xmark") }
                .help("Close")
                .accessibilityLabel("Close")
        }
        .buttonStyle(.borderless)
        .padding(8)
    }

    private var canEdit: Bool {
        detail.may.contains("update") && detail.may.contains("read") && detail.isCurrent && detail.secret?.fields != nil
    }

    private var editHelp: String {
        if !detail.may.contains("update") { return String(localized: "The token may not write this secret.") }
        if !detail.isCurrent { return String(localized: "An old version is shown: edit the current one, or roll back to this.") }
        if detail.secret?.fields == nil { return String(localized: "The current version has no values: undelete it or roll back.") }
        return String(localized: "Edit… — saves a new version")
    }

    private var fieldsGrid: some View {
        let allShown = fields.allSatisfy { detail.revealed.contains($0.key) }
        return VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("Fields").font(.subheadline.weight(.semibold))
                Spacer()
                Button(allShown ? "Hide All" : "Show All") { state.revealAll(!allShown) }
                    .buttonStyle(.borderless)
                    .controlSize(.small)
            }
            Grid(alignment: .leading, horizontalSpacing: 10, verticalSpacing: 4) {
                ForEach(fields) { field in
                    let shown = detail.revealed.contains(field.key)
                    GridRow {
                        Text(verbatim: field.key)
                            .font(.code())
                            .foregroundStyle(.secondary)
                            .textSelection(.enabled)
                        Text(verbatim: shown ? field.value : String(repeating: "•", count: min(max(field.value.count, 8), 16)))
                            .font(.code())
                            .lineLimit(shown ? 6 : 1)
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                        HStack(spacing: 4) {
                            Button { state.reveal(field.key, !shown) } label: { Image(systemName: shown ? "eye.slash" : "eye") }
                                .help(shown ? "Hide" : "Show")
                                .accessibilityLabel(shown ? "Hide" : "Show")
                            Button { state.copy(field.value) } label: { Image(systemName: "doc.on.doc") }
                                .help("Copy — the clipboard is cleared in a minute")
                                .accessibilityLabel("Copy")
                        }
                        .buttonStyle(.borderless)
                    }
                }
            }
        }
    }

    private func versions(_ metadata: VaultMetadata) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("Versions").font(.subheadline.weight(.semibold))
                Spacer()
                if state.writes, detail.may.contains("deleteAll") {
                    Button("Delete All…", role: .destructive) { asking = .deleteAll }
                        .buttonStyle(.borderless)
                        .controlSize(.small)
                }
            }
            ForEach(metadata.versions) { version in
                HStack(spacing: 8) {
                    Button {
                        state.show(String(detail.path.dropFirst(state.folder.count)), version: version.number == metadata.currentVersion ? nil : version.number)
                    } label: {
                        HStack(spacing: 6) {
                            Image(systemName: version.number == detail.shownVersion ? "largecircle.fill.circle" : "circle")
                                .foregroundStyle(version.number == detail.shownVersion ? StudioColor.accent : .secondary)
                            Text(verbatim: "v\(version.number)").monospacedDigit()
                            Text(verbatim: version.created?.formatted(date: .abbreviated, time: .shortened) ?? "")
                                .foregroundStyle(.secondary)
                            if version.number == metadata.currentVersion { Text("current").foregroundStyle(.secondary) }
                            if version.destroyed {
                                Text("destroyed").foregroundStyle(StudioColor.failure)
                            } else if let deleted = version.deleted {
                                Text("deleted \(deleted.formatted(date: .abbreviated, time: .shortened))").foregroundStyle(StudioColor.failure)
                            }
                        }
                    }
                    .buttonStyle(.plain)
                    Spacer()
                    if state.writes { actions(version, metadata) }
                }
                .font(.callout)
            }
        }
    }

    @ViewBuilder private func actions(_ version: VaultVersion, _ metadata: VaultMetadata) -> some View {
        HStack(spacing: 6) {
            if version.number != metadata.currentVersion, version.isReadable, detail.may.contains("update") {
                Button("Roll Back") { Task { await state.rollBack(to: version.number) } }
                    .help("Writes this version's values as a new version.")
            }
            if !version.destroyed {
                if version.deleted != nil {
                    if detail.may.contains("undelete") { Button("Undelete") { Task { await state.change(.undelete, version: version.number) } } }
                } else if detail.may.contains("delete") {
                    Button("Delete") { Task { await state.change(.delete, version: version.number) } }
                        .help("Hides the version's values; Undelete brings them back.")
                }
                if detail.may.contains("destroy") {
                    Button("Destroy…", role: .destructive) { asking = .destroy(version.number) }
                }
            }
        }
        .buttonStyle(.borderless)
        .controlSize(.small)
    }

    private func about(_ metadata: VaultMetadata) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Metadata").font(.subheadline.weight(.semibold))
            Grid(alignment: .leading, horizontalSpacing: 10, verticalSpacing: 3) {
                row("Created", metadata.created?.formatted(date: .abbreviated, time: .shortened))
                row("Updated", metadata.updated?.formatted(date: .abbreviated, time: .shortened))
                row("Versions kept", metadata.maxVersions == 0 ? String(localized: "the mount's setting") : "\(metadata.maxVersions)")
                row("Check-and-set", metadata.casRequired ? String(localized: "required") : String(localized: "not required"))
                ForEach(metadata.custom.keys.sorted(), id: \.self) { key in
                    GridRow {
                        Text(verbatim: key).foregroundStyle(.secondary)
                        Text(verbatim: metadata.custom[key] ?? "").textSelection(.enabled)
                    }
                }
            }
            .font(.caption)
        }
    }

    @ViewBuilder private func row(_ label: LocalizedStringKey, _ value: String?) -> some View {
        if let value, !value.isEmpty {
            GridRow {
                Text(label).foregroundStyle(.secondary)
                Text(verbatim: value).textSelection(.enabled)
            }
        }
    }
}

// MARK: Editing

/// A secret's fields written as a new version, or a new secret; the version it started from is checked on saving,
/// so a change made meanwhile by someone else isn't overwritten.
struct VaultSecretEditor: View {
    struct Draft: Identifiable {
        let id = UUID()
        var path: String
        var isNew: Bool
        var fields: [Row]
        var version: Int?
        /// The fields as opened, to tell whether anything changed.
        var original: [String] = []

        var written: [String] { fields.map { "\($0.key)=\($0.value)" } }

        struct Row: Identifiable {
            let id = UUID()
            var key: String
            var value: String
            var isJSON = false
        }

        init(folder: String) {
            path = folder
            isNew = true
            fields = [Row(key: "", value: "")]
        }

        init(_ detail: VaultMountState.Detail) {
            path = detail.path
            isNew = false
            fields = (detail.secret?.fields ?? []).map { Row(key: $0.key, value: $0.value, isJSON: $0.isJSON) }
            if fields.isEmpty { fields = [Row(key: "", value: "")] }
            version = detail.secret?.version ?? detail.metadata?.currentVersion
            original = written
        }
    }

    let state: VaultMountState
    @State var draft: Draft
    @State private var working = false
    @State private var problem: String?
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 12) {
                Text(draft.isNew ? "New Secret" : "Edit \(draft.path)").font(.headline)
                if draft.isNew {
                    LabeledContent("Path") {
                        HStack(spacing: 2) {
                            Text(verbatim: state.mount.name + "/").foregroundStyle(.secondary)
                            TextField("Path", text: $draft.path, prompt: Text(verbatim: "app/production/db"))
                                .textFieldStyle(.roundedBorder)
                        }
                    }
                }
                // As tall as its fields, scrolling past a dozen.
                ViewThatFits(in: .vertical) {
                    fieldRows
                    ScrollView { fieldRows }
                }
                .frame(maxHeight: 340)
                Button { draft.fields.append(.init(key: "", value: "")) } label: { Label("Add Field", systemImage: "plus") }
                    .buttonStyle(.borderless)
                    .controlSize(.small)
            }
            .padding(16)
            MongoSheetFooter(problem: problem, working: working, waiting: waiting) {
                Button("Cancel") { dismiss() }
                    .buttonStyle(.glass)
                    .keyboardShortcut(.cancelAction)
                Button(draft.isNew ? "Create" : "Save Version") { save() }
                    .buttonStyle(.glassProminent)
                    .keyboardShortcut(.defaultAction)
                    .disabled(waiting != nil || working)
            }
        }
        .frame(width: 600)
    }

    private var fieldRows: some View {
        Grid(alignment: .leading, horizontalSpacing: 8, verticalSpacing: 6) {
            GridRow {
                Text("Key").font(.caption).foregroundStyle(.secondary)
                Text("Value").font(.caption).foregroundStyle(.secondary)
                Color.clear.frame(width: 1, height: 1)
            }
            ForEach($draft.fields) { $row in
                GridRow {
                    TextField("Key", text: $row.key, prompt: Text("key"))
                        .frame(width: 160)
                    TextField("Value", text: $row.value, prompt: Text("value"), axis: .vertical)
                        .lineLimit(1...4)
                    HStack(spacing: 4) {
                        Menu {
                            ForEach([16, 24, 32, 48], id: \.self) { length in
                                Button("\(length) characters") { row.value = generated(length) }
                            }
                        } label: { Image(systemName: "dice") }
                            .menuIndicator(.hidden)
                            .fixedSize()
                            .help("Generate a random value")
                            .accessibilityLabel("Generate a random value")
                        Button { draft.fields.removeAll { $0.id == row.id } } label: { Image(systemName: "minus.circle") }
                            .help("Remove the field")
                            .accessibilityLabel("Remove the field")
                            .disabled(draft.fields.count == 1)
                    }
                    .buttonStyle(.borderless)
                }
            }
        }
        .font(.code())
        .textFieldStyle(.roundedBorder)
    }

    private var path: String { draft.path.trimmingCharacters(in: CharacterSet(charactersIn: "/ ")) }

    private var waiting: String? {
        let keys = draft.fields.map { $0.key.trimmingCharacters(in: .whitespaces) }
        if draft.isNew, path.isEmpty || path.hasSuffix("/") { return String(localized: "The secret needs a path.") }
        if draft.isNew, state.keys.contains(String(path.dropFirst(state.folder.count))), path.hasPrefix(state.folder) {
            return String(localized: "A secret is already there: edit it instead.")
        }
        if !draft.isNew, draft.written == draft.original { return String(localized: "Nothing changed yet.") }
        if keys.contains(where: \.isEmpty) { return String(localized: "Every field needs a key.") }
        if Set(keys).count != keys.count { return String(localized: "Two fields have the same key.") }
        if let bad = draft.fields.first(where: { $0.isJSON && (try? JSONSerialization.jsonObject(with: Data($0.value.utf8), options: .fragmentsAllowed)) == nil }) {
            return String(localized: "\(bad.key) isn't JSON any more.")
        }
        return nil
    }

    private func generated(_ length: Int) -> String {
        let alphabet = Array("ABCDEFGHJKLMNPQRSTUVWXYZabcdefghijkmnopqrstuvwxyz23456789")
        var generator = SystemRandomNumberGenerator()
        return String((0..<length).map { _ in alphabet.randomElement(using: &generator)! })
    }

    private func save() {
        working = true
        problem = nil
        let fields = draft.fields.map { VaultField(key: $0.key.trimmingCharacters(in: .whitespaces), value: $0.value, isJSON: $0.isJSON) }
        let path = path
        let version = draft.isNew ? 0 : draft.version
        Task {
            defer { working = false }
            do {
                try await state.save(path, fields, from: version)
                dismiss()
            } catch let error as VaultError where error.status == 400 && error.localizedDescription.contains("check-and-set") {
                problem = String(localized: "The secret changed since it was opened: close, read it again and edit the newest version.")
            } catch {
                problem = error.localizedDescription
            }
        }
    }
}
