import Environments
import LocalInference
import Observation
import Providers
import Store
import SwiftUI

@MainActor @Observable
final class ServerModelSession {
    var model = ""
    var adapter = ""
    var context = 8192
    var port = 8080
    var local = 18080
    var build = LlamaInstaller.installed()?.tag ?? ""
    var log = ""
    var command: RunningCommand?
    var job: Task<Void, Never>?
    var managed = false
    var ready = false
    private(set) var unreachable = false
    private var probe: Task<Void, Never>?
    var connected: Bool { command != nil }
    var url: String { "http://127.0.0.1:\(local)/v1" }

    func append(_ text: String) {
        log = String((log + text).suffix(16000))
    }

    func stop() {
        probe?.cancel()
        unreachable = false
        ready = false
        job?.cancel()
        command?.stop()
        command = nil
    }

    func restart(_ host: SSHHost) {
        guard let old = command, managed, job == nil else { return }
        stop()
        job = Task {
            defer { job = nil }
            do {
                while old.isRunning { try await Task.sleep(for: .milliseconds(50)) }
                try Task.checkCancellation()
                connect(host, start: true)
            } catch { return }
        }
    }

    func connect(_ host: SSHHost, start: Bool) {
        guard command == nil else { return }
        do {
            let client = try ModelSSH(host)
            let request = ModelHostRequest.serve(model: model, adapter: adapter.isEmpty ? nil : adapter, context: context, port: port)
            let handle = try client.connect(local: local, remote: port, start: start ? try request.encoded() : nil)
            managed = start
            command = handle
            log = ""
            ready = false
            unreachable = false
            probe?.cancel()
            probe = Task { [weak self, local] in
                guard let url = URL(string: "http://127.0.0.1:\(local)/health") else { return }
                var misses = 0
                while !Task.isCancelled {
                    do { try await Task.sleep(for: .seconds(self?.ready == true || misses >= 90 ? 5 : 1)) } catch { return }
                    guard self?.command === handle, handle.isRunning else { return }
                    let request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 2)
                    if let (bytes, response) = try? await URLSession.shared.data(for: request),
                       (response as? HTTPURLResponse)?.statusCode == 200,
                       let data = try? JSONSerialization.jsonObject(with: bytes) as? [String: Any],
                       data["status"] as? String == "ok", self?.command === handle, handle.isRunning {
                        misses = 0
                        self?.unreachable = false
                        self?.ready = true
                    } else {
                        guard self?.command === handle, !Task.isCancelled else { return }
                        misses += 1
                        if misses >= 2 { self?.ready = false }
                        if misses == 5 { self?.unreachable = true }
                        if misses == 90 {
                            self?.append(String(localized: "The server did not become ready. Check the port and log."))
                        }
                    }
                }
            }
            Task { [weak self] in
                for await event in handle.events {
                    guard let self, self.command === handle else { return }
                    switch event {
                    case .output(let text): self.append(text)
                    case .exited(let code):
                        self.append("\n" + String(localized: "SSH exited with status \(code)"))
                        self.ready = false
                        self.command = nil
                    case .failed(let reason):
                        self.append(reason)
                        self.ready = false
                        self.command = nil
                    }
                }
            }
        } catch { log = error.localizedDescription }
    }

    func perform(_ host: SSHHost, request: ModelHostRequest) {
        guard job == nil else { return }
        log = ""
        job = Task {
            defer { job = nil }
            do {
                let payload = try await Task.detached { try request.encoded() }.value
                try Task.checkCancellation()
                log = try await ModelSSH(host).perform(payload)
            } catch { log = error.localizedDescription }
        }
    }

    func check() {
        guard ready, let command, command.isRunning, let endpoint = URL(string: url), job == nil else { return }
        job = Task {
            defer { job = nil }
            do {
                let backend = OpenAICompatibleBackend(server: .init(baseURL: endpoint))
                let result = try await ModelCheck.run(backend, model: "local", checkJSON: true)
                guard self.command === command else { return }
                append("\n" + result.sample + "\n" + String(localized: "First words in \(result.firstTextSeconds.formatted(.number.precision(.fractionLength(1)))) s"))
                append(" · " + String(localized: "Tools") + (result.callsTools ? " ✓" : " ×"))
                append(" · JSON " + (result.validJSON == true ? "✓" : "×") + "\n")
            } catch { append("\n" + error.localizedDescription) }
        }
    }
}

struct ServerModels: View {
    let host: SSHHost
    @Bindable var session: ServerModelSession
    @State private var action: Action?
    private struct TrainingPreview: Identifiable, Sendable {
        let id = UUID()
        let files: [String]
        let lines: [[Substring]]

        init(directory: URL) throws {
            let contents = try ProjectDataset.open(in: directory).files
            files = contents
            lines = contents.map { $0.split(separator: "\n") }
        }
    }

    @State private var dataset: TrainingPreview?
    @State private var preview = 0

    private enum Action: String, Identifiable {
        case install, rollback, start, restart
        var id: String { rawValue }
        var title: LocalizedStringKey {
            switch self {
            case .install: "Install pinned engine"
            case .rollback: "Restore previous engine"
            case .start: "Start remote model"
            case .restart: "Restart remote model"
            }
        }
    }

    var body: some View {
        Form {
            Section {
                LabeledContent("SSH") { Text(verbatim: host.identity).textSelection(.enabled) }
                Text("Use a known SSH host. Management requires AIStudio.app in /Applications on the remote Mac. An existing server only needs SSH.")
                    .font(.caption).foregroundStyle(.secondary)
                VStack(alignment: .leading) {
                    Button("Check remote resources") { session.perform(host, request: .status) }
                    TextField("Build", text: $session.build).frame(maxWidth: 140)
                    Button("Install pinned engine") { action = .install }.disabled(session.build.isEmpty)
                    Button("Restore previous engine") { action = .rollback }
                }
            }.disabled(session.connected || session.job != nil)
            Section("llama.cpp") {
                Group {
                    TextField("Remote GGUF path", text: $session.model)
                    TextField("Remote adapter path (optional)", text: $session.adapter)
                    Picker("Context", selection: $session.context) {
                        ForEach(ModelResources.contexts, id: \.self) { Text(verbatim: "\($0 / 1024)K").tag($0) }
                    }
                    TextField("Remote port", value: $session.port, format: .number.grouping(.never))
                    TextField("Local port", value: $session.local, format: .number.grouping(.never))
                }.disabled(session.connected || session.job != nil)
                if session.connected {
                    if session.ready {
                        LabeledContent("Local endpoint") { Text(verbatim: session.url).textSelection(.enabled) }
                    } else if session.unreachable {
                        Label("No response through SSH. Check that the model has loaded, the remote port is correct and SSH allows TCP forwarding. Retrying…",
                              systemImage: "exclamationmark.triangle")
                            .foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
                    } else {
                        Text("Waiting for llama.cpp…").foregroundStyle(.secondary)
                    }
                    HStack {
                        Button("Check") { session.check() }.disabled(!session.ready || session.job != nil)
                        if session.managed {
                            Button("Restart remote model") { action = .restart }.disabled(session.job != nil)
                        }
                        Button("Disconnect") { session.stop() }
                    }
                    Text("Check sends three sample prompts through SSH. Disconnect also stops a model started here.")
                        .font(.caption)
                } else {
                    VStack(alignment: .leading) {
                        Button("Tunnel to existing server") { session.connect(host, start: false) }
                        Button("Start remote model") { action = .start }.disabled(!session.model.hasPrefix("/"))
                        Button("Train on server…") { chooseDataset() }.disabled(!session.model.hasPrefix("/"))
                    }.disabled(session.job != nil)
                }
            }
            if session.job != nil {
                HStack { ProgressView().controlSize(.small); Button("Cancel") { session.job?.cancel() } }
            }
            if !session.log.isEmpty {
                Section("Log") {
                    Text(verbatim: session.log).textSelection(.enabled).font(.caption.monospaced())
                }
            }
        }
        .formStyle(.grouped)
        .alert(action?.title ?? "llama.cpp", isPresented: Binding(get: { action != nil }, set: { if !$0 { action = nil } }), presenting: action) { choice in
            Button(choice.title) {
                switch choice {
                case .install: session.perform(host, request: .install(build: session.build))
                case .rollback: session.perform(host, request: .restore)
                case .start: session.connect(host, start: true)
                case .restart: session.restart(host)
                }
            }
            Button("Cancel", role: .cancel) {}
        } message: { choice in
            Text(verbatim: host.identity + "\n" + (choice == .install ? session.build : choice == .rollback ? "llama.cpp" : session.model))
        }
        .sheet(item: $dataset) { data in
            VStack(alignment: .leading, spacing: 10) {
                Text("Confirm remote training").font(.title2)
                Text(verbatim: host.identity + "\n" + session.model).textSelection(.enabled)
                Text("Only train.jsonl and valid.jsonl will be sent over SSH. The rank-8 output adapter stays on the server. Training runs for 100 iterations.")
                Picker("File", selection: $preview) {
                    Text(verbatim: "train.jsonl").tag(0)
                    Text(verbatim: "valid.jsonl").tag(1)
                }.pickerStyle(.segmented)
                ScrollView {
                    LazyVStack(alignment: .leading) {
                        ForEach(data.lines[preview].indices, id: \.self) { index in
                            Text(verbatim: String(data.lines[preview][index])).font(.caption.monospaced()).textSelection(.enabled)
                        }
                    }
                }
                HStack {
                    Button("Cancel") { dataset = nil }
                    Spacer()
                    Button("Send and train") {
                        dataset = nil
                        session.perform(host, request: .train(model: session.model, train: data.files[0], validation: data.files[1]))
                    }
                }
            }.padding(20).frame(width: 650, height: 480)
        }
    }

    private func chooseDataset() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        guard panel.runModal() == .OK, let url = panel.url else { return }
        session.job = Task {
            defer { session.job = nil }
            do {
                let data = try await Task.detached { try TrainingPreview(directory: url) }.value
                try Task.checkCancellation()
                preview = 0
                dataset = data
            } catch { session.log = error.localizedDescription }
        }
    }
}
