import AppKit
import LocalInference
import Observation
import StudioArt
import SwiftUI
import Updates

/// How the engine on this Mac loads models, kept in user defaults; the model itself is the provider's model.
enum LocalEngineOptions {
    static let quantizationKey = "localEngine.quantization"
    static let contextKey = "localEngine.contextLength"

    /// `4` unless chosen otherwise; empty is the model's own weights.
    static var quantization: String? {
        let stored = UserDefaults.standard.string(forKey: quantizationKey) ?? "4"
        return stored.isEmpty ? nil : stored
    }

    /// 0 or none: as much as the model and memory allow.
    static var contextLength: Int? {
        let stored = UserDefaults.standard.integer(forKey: contextKey)
        return stored > 0 ? stored : nil
    }

    static var settings: EngineSettings {
        EngineSettings(model: ProviderSettings.model(for: .localEngine), quantization: quantization, contextLength: contextLength)
    }
}

/// Settings → Providers: the engine that runs models on this Mac — installed and updated from its releases — the
/// way it loads them, whether it runs, and how a model does there.
struct LocalEngineSection: View {
    let model: String
    let isDefault: Bool
    private var updates: ToolUpdates { ToolUpdates.engine }
    private var engine: LocalEngine { LocalEngine.shared }
    @AppStorage(LocalEngineOptions.quantizationKey) private var quantization = "4"
    @AppStorage(LocalEngineOptions.contextKey) private var contextLength = 0
    @State private var checking = false
    @State private var check: ModelCheck?
    @State private var checkError: String?
    @State private var showsLog = false
    @State private var modelsSize: Int64?

    var body: some View {
        Section {
            engineRow
            if updates.installed != nil {
                Picker("Quantization", selection: $quantization) {
                    Text("4-bit").tag("4")
                    Text("8-bit").tag("8")
                    Text("The model's own weights").tag("")
                }
                Picker("Context", selection: $contextLength) {
                    Text("As the model and memory allow").tag(0)
                    ForEach([8192, 16384, 32768, 65536, 131072], id: \.self) { length in
                        Text(verbatim: "\(length / 1024)K").tag(length)
                    }
                }
                statusRow
                if let check {
                    checkRow(check)
                }
                if let checkError {
                    Text(verbatim: checkError).font(.caption).foregroundStyle(StudioColor.failure).textSelection(.enabled)
                }
                if showsLog {
                    ScrollView {
                        Text(verbatim: engine.log.suffix(80).joined(separator: "\n"))
                            .font(.caption.monospaced())
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .defaultScrollAnchor(.bottom)
                    .frame(height: 140)
                }
                LabeledContent("Models") {
                    HStack {
                        Text(modelsSize.map { ByteCountFormatter.string(fromByteCount: $0, countStyle: .file) } ?? "—")
                            .foregroundStyle(.secondary)
                        Button("Show in Finder") {
                            try? FileManager.default.createDirectory(at: LocalEngine.modelsFolder, withIntermediateDirectories: true)
                            NSWorkspace.shared.activateFileViewerSelecting([LocalEngine.modelsFolder])
                        }
                    }
                }
            }
        } header: {
            Text("Models on this Mac")
        } footer: {
            Text("mistral.rs runs open models on Apple silicon's GPU, privately and offline once a model is downloaded. Choose “On this Mac · mistral.rs” as the provider and a Hugging Face model, such as \(EngineSettings.suggestedModels[0]); it starts with the first request and stops when AI Studio quits.")
        }
        .task {
            // Not installed: what there is to install, from GitHub.
            if updates.installed == nil, updates.state == .idle { await updates.check(quietly: true) }
            await refreshModelsSize()
        }
        .onChange(of: quantization) { engine.stop() }
        .onChange(of: contextLength) { engine.stop() }
    }

    // MARK: The engine

    private var engineRow: some View {
        ReleaseToolRow(label: "Engine", updates: updates, removeTitle: "Remove the Engine")
    }

    // MARK: Running

    @ViewBuilder private var statusRow: some View {
        LabeledContent("Status") {
            HStack(spacing: 8) {
                switch engine.state {
                case .stopped:
                    Text("Stopped").foregroundStyle(.secondary)
                case .starting:
                    ProgressView().controlSize(.small)
                    Text(verbatim: engine.log.last.map { String($0.suffix(60)) } ?? String(localized: "Starting…"))
                        .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                case .running:
                    TimelineView(.periodic(from: .now, by: 3)) { _ in
                        let memory = engine.memoryFootprint.map { ByteCountFormatter.string(fromByteCount: Int64($0), countStyle: .memory) } ?? "—"
                        Label { Text(verbatim: "\(engine.servedModel ?? "") · \(memory)") } icon: {
                            Image(systemName: "circle.fill").foregroundStyle(StudioColor.success).font(.system(size: 7))
                        }
                        .lineLimit(1)
                    }
                case .failed(let message):
                    Text(verbatim: message).font(.caption).foregroundStyle(StudioColor.failure).lineLimit(2).textSelection(.enabled)
                }
                Spacer()
                Button(showsLog ? "Hide Log" : "Log") { showsLog.toggle() }
                    .buttonStyle(.borderless)
                    .disabled(engine.log.isEmpty)
                switch engine.state {
                case .running, .starting:
                    Button("Stop") { engine.stop() }
                default:
                    Button("Start") { Task { _ = try? await engine.endpoint(for: settings) } }
                }
                Button(checking ? "Checking…" : "Check") { Task { await runCheck() } }
                    .disabled(checking)
                    .help("Starts the model if needed, then measures its speed and whether it calls tools")
            }
        }
        if !isDefault {
            Text("Agents use it once “On this Mac · mistral.rs” is the provider above, or an agent’s own.")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    private func checkRow(_ check: ModelCheck) -> some View {
        LabeledContent("Check") {
            HStack(spacing: 12) {
                Text("First words in \(check.firstTextSeconds.formatted(.number.precision(.fractionLength(1)))) s")
                if let speed = check.tokensPerSecond {
                    Text("\(Int(speed.rounded())) tokens/s")
                }
                Label(check.callsTools ? "Calls tools" : "Doesn’t call tools",
                      systemImage: check.callsTools ? "checkmark.circle.fill" : "xmark.circle.fill")
                    .foregroundStyle(check.callsTools ? StudioColor.success : StudioColor.failure)
            }
            .font(.caption)
        }
        .help(Text(verbatim: check.sample))
    }

    private var settings: EngineSettings {
        EngineSettings(model: model, quantization: LocalEngineOptions.quantization, contextLength: LocalEngineOptions.contextLength)
    }

    private func runCheck() async {
        checking = true
        checkError = nil
        defer { checking = false }
        do {
            let backend = LocalEngineBackend(quantization: LocalEngineOptions.quantization, contextLength: LocalEngineOptions.contextLength)
            check = try await ModelCheck.run(backend, model: model)
        } catch {
            check = nil
            checkError = error.localizedDescription
        }
        await refreshModelsSize()
    }

    private func refreshModelsSize() async {
        let folder = LocalEngine.modelsFolder
        modelsSize = await Task.detached { Self.size(of: folder) }.value
    }

    nonisolated static func size(of folder: URL) -> Int64 {
        guard let items = FileManager.default.enumerator(at: folder, includingPropertiesForKeys: [.totalFileAllocatedSizeKey]) else { return 0 }
        var total: Int64 = 0
        for case let url as URL in items {
            total += Int64((try? url.resourceValues(forKeys: [.totalFileAllocatedSizeKey]).totalFileAllocatedSize) ?? 0)
        }
        return total
    }
}
