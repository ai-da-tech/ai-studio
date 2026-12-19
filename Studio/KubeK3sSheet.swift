import Environments
import Kube
import Store
import StudioArt
import SwiftUI
import Terminals

/// Install k3s on Your Servers, as the kuberneties extension has it: a server and workers reached over SSH, the
/// address the API is reached at, k3s's channel or version, with Traefik or without, and the context's name. The
/// installer runs in a terminal here, where the host's key is accepted and sudo asks its password; then the
/// kubeconfig and token are read with a key login, the workers join one after another, and the context joins the
/// kubeconfig as an imported one does.
struct KubeK3sSheet: View {
    let kubeconfig: URL
    let taken: Set<String>
    let added: (KubeConfigImport.Outcome) -> Void
    let close: () -> Void

    private enum Version: String, CaseIterable, Identifiable {
        case stable, stableWithoutTraefik, latest, specific
        var id: String { rawValue }
        var title: LocalizedStringKey {
            switch self {
            case .stable: "Stable, with Traefik"
            case .stableWithoutTraefik: "Stable, without Traefik"
            case .latest: "Latest, with Traefik"
            case .specific: "A Version…"
            }
        }
    }

    /// A terminal running one host's installer.
    private struct Step {
        let title: String
        let destination: String
        let session: TerminalSession
        let isServer: Bool
    }

    @State private var server = ""
    @State private var port = ""
    @State private var address = ""
    @State private var workersText = ""
    @State private var version = Version.stable
    @State private var specific = ""
    @State private var context = ""
    /// The context was typed, not offered from the server's name.
    @State private var contextTyped = false
    @State private var hosts: [String] = []

    @State private var step: Step?
    @State private var queue: [String] = []
    @State private var token = ""
    @State private var notJoined: [String] = []
    @State private var working = false
    @State private var problem: String?
    @State private var done: String?

    var body: some View {
        VStack(spacing: 0) {
            if let step {
                running(step)
            } else {
                form
            }
            Rectangle().fill(StudioColor.hairline).frame(height: 1)
            footer
        }
        .frame(width: 640, height: 600)
        .onAppear {
            hosts = ProjectSetupCatalog.sshHosts()
            #if DEBUG
            // `-StudioKubeK3sServer host -StudioKubeK3sAddress a -StudioKubeK3sSSHConfig file` fills the form, for a
            // test machine whose host is in a config of its own (Lima's).
            if let host = UserDefaults.standard.string(forKey: "StudioKubeK3sServer") { server = host }
            if let given = UserDefaults.standard.string(forKey: "StudioKubeK3sAddress") { address = given }
            if UserDefaults.standard.bool(forKey: "StudioKubeK3sWithoutTraefik") { version = .stableWithoutTraefik }
            #endif
        }
        .onDisappear { step?.session.close() }
    }

    // MARK: The form

    private var form: some View {
        Form {
            Section {
                HStack {
                    TextField("Server", text: $server, prompt: Text(verbatim: "ubuntu@203.0.113.10"))
                    if !hosts.isEmpty {
                        Menu("Hosts") {
                            ForEach(hosts, id: \.self) { host in Button(host) { server = host } }
                        }
                        .fixedSize()
                    }
                }
                TextField("SSH Port", text: $port, prompt: Text(verbatim: "22"))
                TextField("API Address", text: $address, prompt: Text(verbatim: KubeK3s.host(of: server.trimmingCharacters(in: .whitespaces))))
                TextField("Workers", text: $workersText, prompt: Text("Optional: ubuntu@10.0.0.11 ubuntu@10.0.0.12"))
            } header: {
                Text("Install k3s on Your Servers").font(.headline)
            } footer: {
                Text("A host, user@host or a host of ~/.ssh/config. The API address goes into the server’s certificate and the kubeconfig: the one this Mac reaches it at. Reading what the installer leaves needs a key login; sudo may ask its password in the terminal.")
            }
            Section {
                Picker(selection: $version) {
                    ForEach(Version.allCases) { Text($0.title).tag($0) }
                } label: {
                    Text(verbatim: "k3s")
                }
                if version == .specific {
                    TextField("Version", text: $specific, prompt: Text(verbatim: "v1.31.4+k3s1"))
                }
                TextField("Context", text: Binding(get: { contextTyped ? context : suggestedContext }, set: { context = $0; contextTyped = true }))
            } footer: {
                Text("Installed with k3s’s own installer from get.k3s.io, run on each server.")
            }
        }
        .formStyle(.grouped)
        .onChange(of: server) { if !contextTyped { context = suggestedContext } }
    }

    private var suggestedContext: String {
        let trimmed = server.trimmingCharacters(in: .whitespaces)
        return trimmed.isEmpty ? "" : KubeK3s.suggestedContext(for: trimmed)
    }

    private var options: KubeK3s.Options? {
        let server = server.trimmingCharacters(in: .whitespaces)
        let portText = port.trimmingCharacters(in: .whitespaces)
        let address = address.trimmingCharacters(in: .whitespaces).isEmpty ? KubeK3s.host(of: server) : address.trimmingCharacters(in: .whitespaces)
        let context = (contextTyped ? context : suggestedContext).trimmingCharacters(in: .whitespaces)
        guard KubeK3s.isDestination(server), let workers = KubeK3s.workers(in: workersText) else { return nil }
        guard portText.isEmpty || (Int(portText).map { (1...65535).contains($0) } ?? false) else { return nil }
        let channel = switch version {
        case .stable, .stableWithoutTraefik: "stable"
        case .latest: "latest"
        case .specific: specific.trimmingCharacters(in: .whitespaces)
        }
        guard KubeK3s.isChannel(channel), !address.isEmpty, !address.contains(where: \.isWhitespace), !context.isEmpty else { return nil }
        var sshOptions: [String] = []
        #if DEBUG
        if let config = UserDefaults.standard.string(forKey: "StudioKubeK3sSSHConfig") { sshOptions = ["-F", config] }
        #endif
        return KubeK3s.Options(server: server, port: Int(portText).flatMap { $0 == 22 ? nil : $0 }, address: address, workers: workers,
                               channel: channel, traefik: version != .stableWithoutTraefik, context: context, sshOptions: sshOptions)
    }

    /// What keeps Install from starting, said plainly.
    private var blocker: String? {
        let trimmed = server.trimmingCharacters(in: .whitespaces)
        if trimmed.isEmpty { return String(localized: "Name the server.") }
        if !KubeK3s.isDestination(trimmed) { return String(localized: "The server is a host, user@host or a host of ~/.ssh/config.") }
        if KubeK3s.workers(in: workersText) == nil { return String(localized: "Each worker is a host or user@host, apart by spaces.") }
        if version == .specific, !KubeK3s.isChannel(specific.trimmingCharacters(in: .whitespaces)) { return String(localized: "Write the version as v1.31.4+k3s1.") }
        guard let options else { return String(localized: "Check the port and the address.") }
        if taken.contains(options.context) { return String(localized: "The kubeconfig has \(options.context) already.") }
        return nil
    }

    // MARK: Running

    private func running(_ step: Step) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                switch step.session.state {
                case .running: ProgressView().controlSize(.small)
                case .ended(0): Image(systemName: "checkmark.circle.fill").foregroundStyle(StudioColor.success)
                case .ended: Image(systemName: "xmark.circle.fill").foregroundStyle(StudioColor.failure)
                }
                Text(verbatim: step.title).font(.headline)
                Spacer()
                if !queue.isEmpty {
                    Text("Then \(queue.joined(separator: ", "))").font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            Rectangle().fill(StudioColor.hairline).frame(height: 1)
            TerminalPane(session: step.session)
                .id(step.session.id)
            if let done {
                Rectangle().fill(StudioColor.hairline).frame(height: 1)
                Text(verbatim: done).font(.callout).foregroundStyle(.secondary).textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 8)
            }
        }
        .onChange(of: step.session.state) { _, state in
            if case .ended(let status) = state { Task { await ended(step, status: status) } }
        }
    }

    private var footer: some View {
        HStack(spacing: 8) {
            if let problem = problem ?? (step == nil ? blocker : nil) {
                Label { Text(verbatim: problem).lineLimit(3).textSelection(.enabled) } icon: { Image(systemName: "exclamationmark.triangle.fill") }
                    .foregroundStyle(self.problem == nil ? .secondary : StudioColor.failure)
            }
            Spacer()
            if working { ProgressView().controlSize(.small) }
            if let step {
                if done != nil {
                    Button("Done", action: close).buttonStyle(.glass).keyboardShortcut(.defaultAction)
                } else if step.session.isRunning {
                    Button("Stop") { step.session.close() }
                } else if problem != nil {
                    Button("Back") { back() }
                    if !step.isServer, let options {
                        Button("Skip") {
                            notJoined.append(step.destination)
                            self.problem = nil
                            Task { await advance(options) }
                        }
                    }
                    if !working {
                        Button("Try Again") { self.problem = nil; step.session.restart() }.buttonStyle(.glassProminent).keyboardShortcut(.defaultAction)
                    }
                }
            } else {
                Button("Cancel", action: close).buttonStyle(.glass).keyboardShortcut(.cancelAction)
                Button("Install") { install() }
                    .buttonStyle(.glassProminent)
                    .keyboardShortcut(.defaultAction)
                    .disabled(blocker != nil)
            }
        }
        .controlSize(.small)
        .font(.callout)
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
    }

    private func terminal(_ destination: String, script: String, options: KubeK3s.Options) -> TerminalSession {
        let command = KubeK3s.terminalCommand(destination, script: script, options: options)
        return TerminalSession(name: destination, launch: ProcessLaunch(executable: command[0], arguments: Array(command.dropFirst())))
    }

    private func install() {
        guard let options else { return }
        problem = nil
        notJoined = []
        queue = options.workers
        step = Step(title: String(localized: "Installing k3s on \(options.server)"), destination: options.server,
                    session: terminal(options.server, script: KubeK3s.serverScript(options), options: options), isServer: true)
    }

    /// One host's installer ended: on to the next host, or the kubeconfig once all have; a failure waits.
    private func ended(_ finished: Step, status: Int32?) async {
        guard let options, step?.session.id == finished.session.id else { return }
        guard status == 0 else {
            problem = finished.isServer ? String(localized: "The installation didn’t finish; the terminal says why.")
                : String(localized: "\(finished.destination) didn’t join; the terminal says why.")
            return
        }
        if finished.isServer {
            working = true
            defer { working = false }
            do {
                token = try await KubeK3s.token(options)
            } catch {
                problem = error.localizedDescription
                return
            }
        }
        await advance(options)
    }

    /// The next worker's terminal, or the kubeconfig read and merged.
    private func advance(_ options: KubeK3s.Options) async {
        if let next = queue.first {
            queue.removeFirst()
            step = Step(title: String(localized: "Joining \(next) to the cluster"), destination: next,
                        session: terminal(next, script: KubeK3s.workerScript(serverURL: options.serverURL, token: token, channel: options.channel), options: options),
                        isServer: false)
            return
        }
        working = true
        defer { working = false }
        do {
            let text = try await KubeK3s.kubeconfig(options)
            await KubeK3s.cleanUp(options)
            let outcome = try await KubeConfigImport.merge(text, into: kubeconfig)
            added(outcome)
            var lines = [outcome.summary]
            if !notJoined.isEmpty { lines.append(String(localized: "Didn’t join: \(notJoined.joined(separator: ", ")).")) }
            done = lines.joined(separator: "\n")
        } catch {
            problem = error.localizedDescription
        }
    }

    private func back() {
        step?.session.close()
        step = nil
        problem = nil
        queue = []
    }
}
