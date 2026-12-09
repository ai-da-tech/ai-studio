import CodeEditing
import Kube
import StudioArt
import SwiftUI

/// Install a Helm chart, as the kuberneties extension's Install Chart: found on Artifact Hub by what the user types,
/// then its version, the release's name and namespace (made when missing) and its default values to change. Review
/// Changes runs a server dry run and shows what it would make; Install runs `helm upgrade --install` and waits.
struct KubeHelmInstallSheet: View {
    let cluster: KubeCluster
    let close: () -> Void
    /// Reads the releases again and picks the new one, by its id.
    let installed: (String) async -> Void

    @State private var query = ""
    @State private var found: [KubeChartPackage] = []
    @State private var searching = false
    @State private var highlighted = 0
    @State private var package: KubeChartPackage?
    @State private var versions: [String] = []
    @State private var version = ""
    @State private var release = ""
    @State private var namespace = ""
    @State private var values = ""
    /// The values as they came for the version shown: another version's replace them only while they're untouched.
    @State private var loadedValues = ""
    @State private var editorRevision = 0
    @State private var review: [KubeYAML.Line]?
    @State private var working: String?
    @State private var problem: String?
    @FocusState private var searchFocused: Bool

    var body: some View {
        VStack(spacing: 0) {
            if let package {
                form(package)
            } else {
                search
            }
        }
        .frame(width: 820, height: 640)
        .onAppear {
            searchFocused = true
            #if DEBUG
            if let wanted = UserDefaults.standard.string(forKey: "StudioKubeHelmInstall") { query = wanted }
            #endif
        }
    }

    // MARK: Search

    private var search: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                TextField("Search Artifact Hub", text: $query, prompt: Text("Search Artifact Hub: redis, postgresql, keycloak…"))
                    .textFieldStyle(.plain)
                    .font(.title3)
                    .focused($searchFocused)
                    .onSubmit { pick(highlighted) }
                    .onKeyPress(.downArrow) { move(1); return .handled }
                    .onKeyPress(.upArrow) { move(-1); return .handled }
                    .onKeyPress(.escape) { close(); return .handled }
                if searching { ProgressView().controlSize(.small) }
            }
            .padding(14)
            Rectangle().fill(StudioColor.hairline).frame(height: 1)
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(spacing: 2) {
                        ForEach(Array(found.enumerated()), id: \.element.id) { position, package in
                            row(package, highlighted: position == highlighted)
                                .contentShape(Rectangle())
                                .onTapGesture { pick(position) }
                                .id(position)
                        }
                    }
                    .padding(8)
                }
                .overlay {
                    if found.isEmpty {
                        Group {
                            if let problem {
                                Label { Text(verbatim: problem) } icon: { Image(systemName: "exclamationmark.triangle.fill") }
                                    .foregroundStyle(StudioColor.failure)
                            } else if query.trimmingCharacters(in: .whitespaces).count < 2 {
                                Text("Charts are found on artifacthub.io; only what you type is sent.")
                            } else if !searching {
                                Text("Nothing matches")
                            }
                        }
                        .foregroundStyle(.secondary)
                        .padding()
                    }
                }
                .onChange(of: highlighted) { proxy.scrollTo(highlighted) }
            }
            Rectangle().fill(StudioColor.hairline).frame(height: 1)
            HStack {
                Text("Install into \(cluster.context.name)").foregroundStyle(.secondary)
                Spacer()
                Button("Cancel", action: close).keyboardShortcut(.cancelAction)
            }
            .controlSize(.small)
            .font(.callout)
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
        }
        // Asked once typing pauses, the newest query only.
        .task(id: query) {
            let text = query.trimmingCharacters(in: .whitespaces)
            guard text.count >= 2 else { found = []; return }
            try? await Task.sleep(for: .milliseconds(300))
            guard !Task.isCancelled else { return }
            searching = true
            defer { searching = false }
            do {
                let packages = try await KubeArtifactHub.search(text)
                guard !Task.isCancelled else { return }
                found = packages
                highlighted = 0
                problem = nil
                #if DEBUG
                // `-StudioKubeHelmInstallPick repository/name` goes on with that chart, for screenshots.
                if let wanted = UserDefaults.standard.string(forKey: "StudioKubeHelmInstallPick"),
                   let position = packages.firstIndex(where: { "\($0.repository)/\($0.name)" == wanted }) {
                    pick(position)
                }
                #endif
            } catch {
                if !Task.isCancelled { problem = error.localizedDescription }
            }
        }
    }

    private func row(_ package: KubeChartPackage, highlighted: Bool) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 6) {
                Text(verbatim: package.name).fontWeight(.semibold)
                if package.official {
                    badge("Official", symbol: "checkmark.seal.fill", highlighted: highlighted)
                } else if package.verified {
                    badge("Verified Publisher", symbol: "checkmark.seal", highlighted: highlighted)
                }
                if package.deprecated { badge("Deprecated", symbol: "exclamationmark.triangle", highlighted: highlighted) }
                Spacer(minLength: 8)
                if package.stars > 0 {
                    Label { Text(verbatim: "\(package.stars)") } icon: { Image(systemName: "star") }
                        .labelStyle(.titleAndIcon)
                        .font(.caption)
                        .monospacedDigit()
                }
            }
            HStack(spacing: 6) {
                Text(verbatim: package.repositoryTitle)
                Text(verbatim: "·")
                Text(verbatim: package.appVersion.isEmpty ? package.version : "\(package.version) · app \(package.appVersion)")
            }
            .font(.caption)
            .foregroundStyle(highlighted ? .white.opacity(0.85) : .secondary)
            if !package.description.isEmpty {
                Text(verbatim: package.description)
                    .font(.caption)
                    .foregroundStyle(highlighted ? .white.opacity(0.85) : .secondary)
                    .lineLimit(2)
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .frame(maxWidth: .infinity, alignment: .leading)
        .foregroundStyle(highlighted ? .white : .primary)
        .opacity(package.deprecated && !highlighted ? 0.6 : 1)
        .background(highlighted ? StudioColor.accent : .clear, in: RoundedRectangle(cornerRadius: 7))
    }

    private func badge(_ title: LocalizedStringKey, symbol: String, highlighted: Bool) -> some View {
        Label(title, systemImage: symbol)
            .font(.caption2)
            .foregroundStyle(highlighted ? .white : StudioColor.accent)
            .padding(.horizontal, 5)
            .padding(.vertical, 1)
            .background(Capsule().fill(highlighted ? Color.white.opacity(0.2) : StudioColor.accent.opacity(0.12)))
    }

    private func move(_ step: Int) {
        guard !found.isEmpty else { return }
        highlighted = (highlighted + step + found.count) % found.count
    }

    private func pick(_ position: Int) {
        guard found.indices.contains(position) else { return }
        let chosen = found[position]
        package = chosen
        release = KubeArtifactHub.isReleaseName(chosen.name) ? chosen.name : ""
        namespace = !cluster.namespace.isEmpty ? cluster.namespace : cluster.namespaceFilter.first ?? chosen.name
        versions = [chosen.version]
        version = chosen.version
        values = ""
        loadedValues = ""
        review = nil
        problem = nil
    }

    // MARK: The release

    private var nameProblem: LocalizedStringKey? {
        if release.isEmpty { return "Name the release" }
        if !KubeArtifactHub.isReleaseName(release) { return "Lowercase letters, digits and dashes, at most 53" }
        if !KubeArtifactHub.isReleaseName(namespace) { return "Name the namespace" }
        return nil
    }

    private func form(_ package: KubeChartPackage) -> some View {
        VStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 8) {
                    Button {
                        self.package = nil
                        review = nil
                        problem = nil
                    } label: { Image(systemName: "chevron.left") }
                    .buttonStyle(.borderless)
                    .help("Another chart")
                    .disabled(working != nil)
                    Image(systemName: "ferry").foregroundStyle(.secondary)
                    Text("Install \(package.name) into \(cluster.context.name)").font(.headline)
                    Text(verbatim: package.repositoryTitle).foregroundStyle(.tertiary)
                    Spacer()
                }
                HStack(spacing: 8) {
                    Picker("Version", selection: $version) {
                        ForEach(versions, id: \.self) { Text(verbatim: $0).tag($0) }
                    }
                    .fixedSize()
                    TextField("Release", text: $release, prompt: Text("Release name"))
                        .textFieldStyle(.roundedBorder)
                        .frame(width: 200)
                    if cluster.namespaceFilter.isEmpty {
                        TextField("Namespace", text: $namespace, prompt: Text("Namespace"))
                            .textFieldStyle(.roundedBorder)
                            .frame(width: 180)
                            .help("Made when it doesn't exist")
                    } else {
                        Picker("Namespace", selection: $namespace) {
                            ForEach(cluster.namespaceFilter, id: \.self) { Text(verbatim: $0).tag($0) }
                        }
                        .fixedSize()
                    }
                    Spacer()
                }
                .disabled(review != nil || working != nil)
            }
            .controlSize(.small)
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            Rectangle().fill(StudioColor.hairline).frame(height: 1)
            Group {
                if let review {
                    KubeDiffList(lines: review)
                } else if loadedValues.isEmpty {
                    ProgressView().controlSize(.small)
                } else {
                    CodeEditorView(text: $values, url: URL(filePath: "/helm/\(package.name)/values.yaml"))
                        .id(editorRevision)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            Rectangle().fill(StudioColor.hairline).frame(height: 1)
            footer
        }
        .task(id: package.id) {
            if let all = try? await KubeArtifactHub.versions(of: package), !all.isEmpty {
                versions = all.contains(version) ? all : [version] + all
            }
        }
        .task(id: "\(package.id)|\(version)") {
            guard !version.isEmpty else { return }
            do {
                let defaults = try await KubeArtifactHub.values(of: package, version: version)
                guard !Task.isCancelled else { return }
                if values == loadedValues {
                    values = defaults
                    editorRevision += 1
                }
                loadedValues = defaults
            } catch {
                problem = error.localizedDescription
                if loadedValues.isEmpty { loadedValues = "\n" }
            }
            #if DEBUG
            if UserDefaults.standard.bool(forKey: "StudioKubeHelmInstallReview") { await run(package, dryRun: true) }
            #endif
        }
    }

    private var footer: some View {
        HStack(spacing: 8) {
            if let problem {
                Label { Text(verbatim: problem).textSelection(.enabled).lineLimit(4) } icon: { Image(systemName: "exclamationmark.triangle.fill") }
                    .foregroundStyle(StudioColor.failure)
            } else if let working {
                Text(verbatim: working).foregroundStyle(.secondary)
            } else if review != nil {
                Text("What helm would make, checked by the cluster; nothing is installed yet. Secrets are left out.")
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
            } else if let nameProblem {
                Text(nameProblem).foregroundStyle(.orange)
            } else {
                Text("The chart's default values: change what you need, delete the rest.")
                    .foregroundStyle(.secondary)
            }
            Spacer()
            if working != nil { ProgressView().controlSize(.small) }
            if let package {
                if review != nil {
                    Button("Back to Editing") { review = nil }
                        .disabled(working != nil)
                    Button("Install") { Task { await run(package, dryRun: false) } }
                        .keyboardShortcut(.return, modifiers: .command)
                        .buttonStyle(.borderedProminent)
                        .disabled(working != nil)
                } else {
                    Button("Cancel", action: close)
                        .keyboardShortcut(.cancelAction)
                    Button("Review Changes") { Task { await run(package, dryRun: true) } }
                        .keyboardShortcut(.return, modifiers: .command)
                        .buttonStyle(.borderedProminent)
                        .disabled(working != nil || nameProblem != nil || loadedValues.isEmpty)
                }
            }
        }
        .controlSize(.small)
        .font(.callout)
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
    }

    /// helm with the values in a file only the user can read, deleted as helm ends.
    private func run(_ package: KubeChartPackage, dryRun: Bool) async {
        working = dryRun ? String(localized: "Asking the cluster…") : String(localized: "Installing, waiting for the release to be ready…")
        defer { working = nil }
        let folder = FileManager.default.temporaryDirectory.appending(path: "ai-studio-helm-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: folder) }
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            let file = folder.appending(path: "values.yaml")
            try Data(values.utf8).write(to: file)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path(percentEncoded: false))
            let output = try await KubeHelmCommand.run(
                KubeHelmCommand.install(release: release, namespace: namespace, package: package, version: version,
                                        valuesFile: file.path(percentEncoded: false), dryRun: dryRun),
                context: cluster.context.name, kubeconfig: cluster.kubeconfig)
            problem = nil
            if dryRun {
                guard let manifest = KubeHelmCommand.manifest(ofJSON: output) else {
                    problem = String(localized: "helm didn't print the release it would make.")
                    return
                }
                review = KubeYAML.diff("", KubeManifest.withoutSecrets(manifest))
            } else {
                await installed("\(namespace)/\(release)")
                close()
            }
        } catch {
            review = nil
            problem = error.localizedDescription
        }
    }
}
