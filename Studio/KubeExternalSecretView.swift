import Kube
import StudioArt
import SwiftUI
import Vault

/// The project's Vaults, for the Kubernetes page to send an ExternalSecret's keys to the Vault page.
struct VaultLinks {
    var entries: [ProjectMCP.VaultEntry] = []
    /// Opens a Vault of the project (by its server's name) at a secret's full path, mount first.
    var open: (@MainActor (_ vault: String, _ path: String) -> Void)?

    /// The project's Vault a store's server is: the same address, else the only Vault the project has (a cluster
    /// often reaches Vault by an inside address the Mac doesn't use).
    func entry(for server: String) -> (entry: ProjectMCP.VaultEntry, sameAddress: Bool)? {
        let address = VaultConnection(address: server).address
        if let same = entries.first(where: { $0.connection.address == address }) { return (same, true) }
        return entries.count == 1 ? (entries[0], false) : nil
    }
}

extension EnvironmentValues {
    @Entry var vaultLinks = VaultLinks()
}

/// An ExternalSecret's sync beside its details: sync now, why it fails as the operator's log says, and each key's
/// place in Vault — looked up with the project's own Vault sign-in and opened on the Vault page.
struct KubeExternalSecretSection: View {
    let secret: KubeExternalSecret
    let client: KubeClient
    let allowsChanges: Bool
    let reload: (() async -> Void)?
    @Environment(\.vaultLinks) private var vaults
    @State private var store: KubeSecretStore?
    @State private var why: String?
    @State private var readingWhy = false
    @State private var syncing = false
    @State private var asked: Date?
    @State private var problem: String?
    @State private var checks: [String: Check] = [:]
    @State private var checking = false

    enum Check: Equatable {
        case found([String]), missing, noField(String, [String]), denied(String), failed(String)
    }

    var body: some View {
        Section("External Secret") {
            LabeledContent {
                HStack(spacing: 8) {
                    if syncing { ProgressView().controlSize(.small) }
                    Button("Sync Now") { sync() }
                        .disabled(!allowsChanges || syncing)
                        .help(allowsChanges ? "Asks the operator to read the store now rather than at the next refresh (the force-sync annotation)."
                                            : "The project's Kubernetes server is read-only, so the page doesn't change the cluster.")
                }
            } label: {
                if let asked {
                    Text("Asked \(asked.formatted(date: .omitted, time: .standard)); the operator syncs within seconds.")
                        .foregroundStyle(.secondary)
                } else {
                    Text("Read the store now rather than at the next refresh").foregroundStyle(.secondary)
                }
            }
            if let problem {
                Label { Text(verbatim: problem).textSelection(.enabled) } icon: { Image(systemName: "exclamationmark.triangle.fill") }
                    .foregroundStyle(StudioColor.failure)
            }
            if secret.ready == false {
                LabeledContent("Why") {
                    if readingWhy {
                        ProgressView().controlSize(.small)
                    } else {
                        Text(verbatim: why ?? String(localized: "The operator's log says no more, or can't be read."))
                            .foregroundStyle(why == nil ? .secondary : StudioColor.failure)
                            .textSelection(.enabled)
                            .multilineTextAlignment(.trailing)
                    }
                }
            }
        }
        .task(id: secret.ready) { await readWhy() }
        .task(id: secret.storeName) {
            store = try? await client.secretStore(of: secret)
            #if DEBUG
            // `-StudioESOCheck YES` looks the keys up in Vault, `-StudioESOOpenVault YES` opens the first, for screenshots.
            if let vault = store?.vault, let linked = vaults.entry(for: vault.server) {
                if UserDefaults.standard.bool(forKey: "StudioESOCheck") { check(linked.entry) }
                if UserDefaults.standard.bool(forKey: "StudioESOOpenVault"), let first = secret.entries.first {
                    vaults.open?(linked.entry.name, vault.fullPath(first.key))
                }
            }
            #endif
        }
        keysSection(store?.vault)
    }

    /// The keys read from the store; with a Vault store, as Vault paths that can be looked up and opened.
    @ViewBuilder private func keysSection(_ vault: KubeSecretStore.Vault?) -> some View {
        let linked = vault.flatMap { vaults.entry(for: $0.server) }
        Section {
            ForEach(secret.entries) { entry in
                let path = vault?.fullPath(entry.key) ?? entry.key
                LabeledContent {
                    HStack(spacing: 6) {
                        VStack(alignment: .trailing, spacing: 2) {
                            Text(verbatim: path + (entry.property.map { " #" + $0 } ?? ""))
                                .font(.system(size: 12, design: .monospaced))
                                .textSelection(.enabled)
                            if let check = checks[entry.id] { checkText(check, property: entry.property) }
                        }
                        if let linked, !entry.isSearch {
                            Button { vaults.open?(linked.entry.name, path) } label: { Image(systemName: "arrow.up.forward.square") }
                                .buttonStyle(.borderless)
                                .help("Open in Vault")
                                .accessibilityLabel("Open in Vault")
                        }
                    }
                } label: {
                    Text(verbatim: entry.secretKey ?? (entry.isSearch ? String(localized: "found under") : String(localized: "all of")))
                }
            }
        } header: {
            HStack {
                if let vault {
                    Text("Vault")
                    Text(verbatim: vault.server).foregroundStyle(.secondary).textCase(nil)
                } else {
                    Text("Remote Keys")
                    if let provider = store?.provider { Text(verbatim: provider).foregroundStyle(.secondary).textCase(nil) }
                }
                Spacer()
                if let vault, let linked {
                    if checking { ProgressView().controlSize(.mini) }
                    Button("Check in Vault") { check(linked.entry) }
                        .buttonStyle(.borderless)
                        .controlSize(.small)
                        .disabled(checking)
                        .help(linked.sameAddress
                              ? "Looks each key up in Vault with your sign-in of \(linked.entry.name): whether the secret and its field are there. Values aren't shown."
                              : "Looks each key up in \(linked.entry.name) (\(linked.entry.connection.address)), the project's only Vault — the cluster names it \(vault.server). Values aren't shown.")
                } else if vault != nil {
                    Text("Add a Vault server to the project to look keys up").font(.caption).foregroundStyle(.secondary).textCase(nil)
                }
            }
        }
    }

    @ViewBuilder private func checkText(_ check: Check, property: String?) -> some View {
        switch check {
        case .found(let fields):
            Text("There: \(fields.joined(separator: ", "))").font(.caption).foregroundStyle(StudioColor.success)
        case .missing:
            Text("Vault has no such secret.").font(.caption).foregroundStyle(StudioColor.failure)
        case .noField(let field, let fields):
            Text("No field \(field); it has \(fields.joined(separator: ", ")).").font(.caption).foregroundStyle(StudioColor.failure)
        case .denied(let message):
            Text("Your token may not read it either: \(message)").font(.caption).foregroundStyle(.secondary)
        case .failed(let message):
            Text(verbatim: message).font(.caption).foregroundStyle(StudioColor.failure)
        }
    }

    private func readWhy() async {
        guard secret.ready == false else {
            why = nil
            return
        }
        readingWhy = true
        why = await client.externalSecretError(secret.name, namespace: secret.namespace)
        readingWhy = false
    }

    private func sync() {
        syncing = true
        problem = nil
        Task {
            defer { syncing = false }
            do {
                let now = Date.now
                try await client.forceSync(secret.name, namespace: secret.namespace, at: now)
                asked = now
                // The operator answers within a second or two; the list is read again to show it.
                try? await Task.sleep(for: .seconds(3))
                await reload?()
                await readWhy()
            } catch {
                problem = error.localizedDescription
            }
        }
    }

    /// Each key read with the user's own Vault token: whether the secret and its field are there, by field names only.
    private func check(_ linked: ProjectMCP.VaultEntry) {
        guard let vault = store?.vault else { return }
        checking = true
        let entries = secret.entries.filter { !$0.isSearch }
        let client = VaultClient(linked.connection)
        Task {
            defer { checking = false }
            guard await client.hasToken else {
                problem = String(localized: "Sign in to \(linked.name) on the Databases page first.")
                return
            }
            let mounts: [VaultMount]
            do {
                mounts = try await client.mounts()
            } catch {
                problem = error.localizedDescription
                return
            }
            var found: [String: Check] = [:]
            for entry in entries {
                let path = vault.fullPath(entry.key)
                guard let mount = mounts.filter({ path.hasPrefix($0.path) }).max(by: { $0.path.count < $1.path.count }) else {
                    found[entry.id] = .failed(String(localized: "No KV mount of \(path) that your token may see."))
                    continue
                }
                do {
                    let secret = try await client.read(mount, String(path.dropFirst(mount.path.count)), version: entry.version.flatMap(Int.init))
                    guard let fields = secret?.fields?.map(\.key) else {
                        found[entry.id] = .missing
                        continue
                    }
                    if let property = entry.property, !fields.contains(property), !property.contains(".") {
                        found[entry.id] = .noField(property, fields)
                    } else {
                        found[entry.id] = .found(fields)
                    }
                } catch let error as VaultError where error.isPermissionDenied {
                    found[entry.id] = .denied(error.localizedDescription)
                } catch {
                    found[entry.id] = .failed(error.localizedDescription)
                }
            }
            checks = found
        }
    }
}
