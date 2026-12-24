import Kube
import StudioArt
import SwiftUI
import UniformTypeIdentifiers

/// New Secret and ConfigMap helpers, as the kuberneties extension has them: an image pull Secret from registry
/// credentials, a TLS Secret from a certificate and key (checked against each other and for expiry), and a Secret
/// or ConfigMap from a .env file or from files. Values are never shown; the cluster checks the object first, and one
/// that exists is replaced only when asked again.
struct KubeSecretSheet: View {
    enum Mode: String, Identifiable {
        case registry, tls, dotEnv, files
        var id: String { rawValue }

        var title: LocalizedStringKey {
            switch self {
            case .registry: "New Image Pull Secret"
            case .tls: "New TLS Secret"
            case .dotEnv: "New Secret or ConfigMap From a .env File"
            case .files: "New Secret or ConfigMap From Files"
            }
        }
    }

    let cluster: KubeCluster
    let mode: Mode
    let close: () -> Void
    let open: (KubeLink) -> Void

    @State private var name = ""
    @State private var namespace = ""
    @State private var asSecret = true
    // Registry
    @State private var server = KubeSecretBuilder.registries[0].server
    @State private var customServer = ""
    @State private var username = ""
    @State private var password = ""
    @State private var email = ""
    // TLS
    @State private var certificate: (name: String, text: String)?
    @State private var key: (name: String, text: String)?
    // .env and files
    @State private var files: [(name: String, key: String, data: Data)] = []
    @State private var variables: [(String, String)] = []
    /// What the file dialog chooses, kept after it closes; `importing` shows it.
    @State private var choosing = Choosing.files
    @State private var importing = false
    @State private var problem: String?
    @State private var working = false
    /// The object exists: Create again replaces it.
    @State private var exists = false

    private enum Choosing { case certificate, key, dotEnv, files }
    private static let other = "other"

    private var namespaces: [String] { cluster.namespaceFilter.isEmpty ? cluster.namespaces : cluster.namespaceFilter }

    var body: some View {
        VStack(spacing: 0) {
            Form {
                Section {
                    TextField("Name", text: $name, prompt: Text(verbatim: placeholder))
                    Picker("Namespace", selection: $namespace) {
                        ForEach(namespaces, id: \.self) { Text(verbatim: $0).tag($0) }
                    }
                    if mode == .dotEnv || mode == .files {
                        Picker("Make", selection: $asSecret) {
                            Text("Secret").tag(true)
                            Text("ConfigMap").tag(false)
                        }
                        .pickerStyle(.segmented)
                    }
                } header: {
                    Text(mode.title).font(.headline)
                }
                switch mode {
                case .registry: registry
                case .tls: tls
                case .dotEnv: dotEnv
                case .files: fileList
                }
            }
            .formStyle(.grouped)
            Rectangle().fill(StudioColor.hairline).frame(height: 1)
            footer
        }
        .frame(width: 560, height: 520)
        .onAppear {
            namespace = [cluster.namespace, "default"].first { !$0.isEmpty && namespaces.contains($0) } ?? namespaces.first ?? "default"
            asSecret = mode != .files
        }
        .onChange(of: name) { exists = false }
        .onChange(of: namespace) { exists = false }
        .fileImporter(isPresented: $importing, allowedContentTypes: [.item], allowsMultipleSelection: choosing == .files) { result in
            read(result)
        }
    }

    private var placeholder: String {
        switch mode {
        case .registry: "registry-credentials"
        case .tls: "site-tls"
        case .dotEnv: "app-env"
        case .files: "app-files"
        }
    }

    // MARK: Modes

    @ViewBuilder private var registry: some View {
        Section {
            Picker("Registry", selection: $server) {
                ForEach(KubeSecretBuilder.registries) { Text(verbatim: "\($0.title) — \($0.server)").tag($0.server) }
                Divider()
                Text("Other…").tag(Self.other)
            }
            if server == Self.other {
                TextField("Server", text: $customServer, prompt: Text(verbatim: "registry.example.com"))
            }
            TextField("Username", text: $username)
            SecureField("Password or Token", text: $password)
            TextField("Email", text: $email, prompt: Text("Optional"))
        } footer: {
            Text("Pods name it under imagePullSecrets to pull from this registry.").foregroundStyle(.secondary)
        }
    }

    @ViewBuilder private var tls: some View {
        Section {
            fileRow("Certificate", chosen: certificate?.name) { choose(.certificate) }
            fileRow("Private Key", chosen: key?.name) { choose(.key) }
        }
        if let certificate {
            let check = KubeSecretBuilder.checkTLS(certificate: certificate.text, key: key?.text)
            Section {
                if let subject = check.subject { LabeledContent("Issued to") { Text(verbatim: subject).textSelection(.enabled) } }
                if let issuer = check.issuer { LabeledContent("Issued by") { Text(verbatim: issuer).textSelection(.enabled) } }
                if !check.names.isEmpty { LabeledContent("Names") { Text(verbatim: check.names.joined(separator: ", ")).textSelection(.enabled) } }
                if let from = check.validFrom { LabeledContent("Valid from", value: from.formatted(date: .abbreviated, time: .shortened)) }
                if let until = check.validUntil { LabeledContent("Valid Until", value: until.formatted(date: .abbreviated, time: .shortened)) }
                if let fingerprint = check.fingerprint {
                    VStack(alignment: .leading, spacing: 4) {
                        HStack {
                            Text("SHA-256 fingerprint")
                            Spacer()
                            Button("Copy fingerprint", systemImage: "doc.on.doc") {
                                NSPasteboard.general.clearContents()
                                NSPasteboard.general.setString(fingerprint, forType: .string)
                            }.labelStyle(.iconOnly).buttonStyle(.borderless).help("Copy fingerprint")
                        }
                        Text(verbatim: fingerprint).font(.system(.caption, design: .monospaced))
                            .textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                    }
                }
                if let problem = check.problem {
                    Label { Text(verbatim: problem) } icon: { Image(systemName: "exclamationmark.triangle.fill") }.foregroundStyle(StudioColor.failure)
                } else if check.isGood {
                    Label("The key belongs to the certificate", systemImage: "checkmark.seal.fill").foregroundStyle(StudioColor.success)
                }
            }
        }
    }

    @ViewBuilder private var dotEnv: some View {
        Section {
            fileRow(".env File", chosen: files.first?.name) { choose(.dotEnv) }
            if !variables.isEmpty {
                LabeledContent("Keys") {
                    Text(verbatim: variables.map(\.0).joined(separator: ", ")).foregroundStyle(.secondary).lineLimit(4)
                }
            }
        } footer: {
            Text("Each variable becomes a key; the values aren't shown.").foregroundStyle(.secondary)
        }
    }

    @ViewBuilder private var fileList: some View {
        Section {
            ForEach(Array(files.enumerated()), id: \.offset) { index, file in
                HStack {
                    Image(systemName: "doc").foregroundStyle(.secondary)
                    Text(verbatim: file.key)
                    Spacer()
                    Text(file.data.count.formatted(.byteCount(style: .file))).foregroundStyle(.secondary).monospacedDigit()
                    Button { files.remove(at: index) } label: { Image(systemName: "minus.circle") }
                        .buttonStyle(.borderless)
                        .help("Leave it out")
                }
            }
            Button("Add Files…") { choose(.files) }
        } footer: {
            Text("Each file becomes a key named after it.").foregroundStyle(.secondary)
        }
    }

    private func fileRow(_ title: LocalizedStringKey, chosen: String?, choose: @escaping () -> Void) -> some View {
        LabeledContent(title) {
            HStack {
                if let chosen { Text(verbatim: chosen).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle) }
                Button(chosen == nil ? "Choose…" : "Change…", action: choose)
            }
        }
    }

    private var footer: some View {
        HStack(spacing: 8) {
            if let problem {
                Label { Text(verbatim: problem).lineLimit(3).textSelection(.enabled) } icon: { Image(systemName: "exclamationmark.triangle.fill") }
                    .foregroundStyle(exists ? .orange : StudioColor.failure)
            }
            Spacer()
            if working { ProgressView().controlSize(.small) }
            Button("Cancel", action: close).buttonStyle(.glass).keyboardShortcut(.cancelAction)
            Button(exists ? "Replace" : "Create") { Task { await create() } }
                .buttonStyle(.glassProminent)
                .keyboardShortcut(.defaultAction)
                .disabled(working || manifest == nil)
        }
        .controlSize(.small)
        .font(.callout)
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
    }

    // MARK: Making it

    /// The object as YAML, once all it needs is there.
    private var manifest: String? {
        guard KubeSecretBuilder.isName(name), !namespace.isEmpty else { return nil }
        switch mode {
        case .registry:
            let target = server == Self.other ? customServer.trimmingCharacters(in: .whitespaces) : server
            guard !target.isEmpty, !username.isEmpty, !password.isEmpty else { return nil }
            return KubeSecretBuilder.registrySecret(name: name, namespace: namespace, server: target, username: username, password: password, email: email)
        case .tls:
            guard let certificate, let key, KubeSecretBuilder.checkTLS(certificate: certificate.text, key: key.text).isGood else { return nil }
            return KubeSecretBuilder.tlsSecret(name: name, namespace: namespace, certificate: certificate.text, key: key.text)
        case .dotEnv:
            guard !variables.isEmpty else { return nil }
            return KubeSecretBuilder.dataObject(secret: asSecret, name: name, namespace: namespace, entries: variables.map { ($0.0, Data($0.1.utf8)) })
        case .files:
            guard !files.isEmpty else { return nil }
            return KubeSecretBuilder.dataObject(secret: asSecret, name: name, namespace: namespace, entries: files.map { ($0.key, $0.data) })
        }
    }

    private func choose(_ what: Choosing) {
        choosing = what
        importing = true
    }

    private func read(_ result: Result<[URL], Error>) {
        guard case .success(let urls) = result else { return }
        let target = choosing
        problem = nil
        for url in urls {
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            guard let data = try? Data(contentsOf: url) else {
                problem = String(localized: "\(url.lastPathComponent) can't be read.")
                continue
            }
            let text = String(decoding: data, as: UTF8.self)
            switch target {
            case .certificate: certificate = (url.lastPathComponent, text)
            case .key: key = (url.lastPathComponent, text)
            case .dotEnv:
                files = [(url.lastPathComponent, "", data)]
                variables = KubeSecretBuilder.dotEnv(text)
                if variables.isEmpty { problem = String(localized: "\(url.lastPathComponent) has no variables.") }
            case .files:
                let key = KubeSecretBuilder.key(forFile: url.lastPathComponent)
                files.removeAll { $0.key == key }
                files.append((url.lastPathComponent, key, data))
            }
        }
        if name.isEmpty, mode == .dotEnv || mode == .files, let first = files.first {
            let base = first.name.lowercased().replacing(/[^a-z0-9]+/, with: "-").trimmingCharacters(in: CharacterSet(charactersIn: "-"))
            if KubeSecretBuilder.isName(base) { name = base }
        }
    }

    /// Checked by the cluster first; an object that exists is replaced only on the second press.
    private func create() async {
        guard let manifest, let client = cluster.client else { return }
        let size = manifest.utf8.count
        guard size < 1_000_000 else {
            problem = String(localized: "Kubernetes keeps at most 1 MB in one object; this is \(size.formatted(.byteCount(style: .file))).")
            return
        }
        working = true
        defer { working = false }
        do {
            let parsed = try KubeManifest(manifest)
            if !exists {
                let review = try await client.apply(parsed, namespace: namespace, dryRun: true)
                if review.first?.before != nil {
                    exists = true
                    problem = String(localized: "\(name) already exists in \(namespace). Replace it?")
                    return
                }
            }
            let applied = try await client.apply(parsed, namespace: namespace, dryRun: false)
            close()
            if let object = applied.first {
                open(KubeLink(kind: object.plural, name: object.document.name, namespace: object.namespace))
            }
        } catch {
            problem = error.localizedDescription
        }
    }
}
