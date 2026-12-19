import AppKit
import LocalInference
import Observation
import StudioArt
import SwiftUI
import Updates

/// How the engine on this Mac loads models, kept in user defaults; the model itself is the provider's model.
enum LocalEngineOptions {
    static let llamaContextKey = "llamaCpp.contextLength"

    /// llama.cpp's context: 0 or none is its default, 32K.
    static var llamaContext: Int? {
        let stored = UserDefaults.standard.integer(forKey: llamaContextKey)
        return stored > 0 ? stored : nil
    }
}

/// Settings → Providers: the engine that runs models on this Mac — installed and updated from its releases — the
/// way it loads them, whether it runs, and how a model does there.
struct LocalEngineSection: View {
    private var updates: ToolUpdates { ToolUpdates.llama }
    private var engine: LocalEngine { LocalEngine.llama }
    @AppStorage(LocalEngineOptions.llamaContextKey) private var llamaContext = 0
    /// llama.cpp's model, typed or picked: a GGUF repository on Hugging Face or a `.gguf` file.
    @AppStorage(ProviderSettings.modelKey(for: .llamaCpp)) private var llamaModel = ""
    @State private var checking = false
    @State private var check: ModelCheck?
    @State private var checkError: String?
    @State private var showsLog = false
    @State private var modelsSize: Int64?

    var body: some View {
        Group {
            Section {
                engineRow
                if updates.installed != nil {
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
                                .font(.code(-2))
                                .textSelection(.enabled)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        .defaultScrollAnchor(.bottom)
                        .frame(height: 140)
                    }
                }
            } footer: {
                Text("llama.cpp runs GGUF models — quantized ahead, as the mixture-of-experts models that are fast on a laptop are published. Its provider is “On this Mac · llama.cpp”: pick it for an agent on the Agents page. The model downloads with the first request; one engine holds a model at a time.")
            }
            if updates.installed != nil {
                // What it loads models with by default. The model itself is chosen in My Models, its sampling on it.
                Section {
                    Picker("Context", selection: $llamaContext) {
                        Text("32K").tag(0)
                        ForEach([8192, 16384, 32768, 65536, 131072], id: \.self) { length in
                            Text(verbatim: "\(length / 1024)K").tag(length)
                        }
                    }
                } header: {
                    // The engine is named in the strip's switch above, not again in each header.
                    Text("Defaults")
                } footer: {
                    Text("A change here stops the engine; the next request starts it again with the new settings.")
                }
                Section {
                    LabeledContent("Models Folder") {
                        HStack {
                            Text(modelsSize.map { ByteCountFormatter.string(fromByteCount: $0, countStyle: .file) } ?? "—")
                                .foregroundStyle(.secondary)
                            Button("Show in Finder") {
                                try? FileManager.default.createDirectory(at: modelsFolder, withIntermediateDirectories: true)
                                NSWorkspace.shared.activateFileViewerSelecting([modelsFolder])
                            }
                        }
                    }
                } header: {
                    Text("Storage")
                }
            }
        }
        .task {
            // What there is to install or update, from GitHub: the tab says whether each engine is current.
            if updates.state == .idle { await updates.check(quietly: true) }
            await refreshModelsSize()
        }
        .onChange(of: llamaModel) { if engine.settings?.model != runModel { engine.stop() } }
        .onChange(of: llamaContext) { engine.stop() }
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

    private var modelsFolder: URL { LocalEngine.llamaModelsFolder }

    private var runModel: String {
        llamaModel.isEmpty ? EngineSettings.suggestedGGUF[0] : llamaModel
    }

    private var settings: EngineSettings {
        EngineSettings(model: runModel, contextLength: LocalEngineOptions.llamaContext)
    }

    private func runCheck() async {
        checking = true
        checkError = nil
        defer { checking = false }
        do {
            let backend = LocalEngineBackend(contextLength: LocalEngineOptions.llamaContext)
            check = try await ModelCheck.run(backend, model: runModel)
        } catch {
            check = nil
            checkError = error.localizedDescription
        }
        await refreshModelsSize()
    }

    private func refreshModelsSize() async {
        let folder = modelsFolder
        modelsSize = await Task.detached {
            Self.size(of: folder)
        }.value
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

/// A model's sampling in its engine's section: each value as its card recommends, or empty for the engine's own.
struct SamplingEditor: View {
    let model: String
    /// Shown open in a section of its own, without the disclosure.
    var inline = false
    @State private var sampling = Sampling()
    @State private var expanded = false

    var body: some View {
        Group {
            if inline {
                fields
            } else {
                DisclosureGroup(isExpanded: $expanded) {
                    fields
                } label: {
                    HStack {
                        Text("Sampling")
                        Spacer()
                        Text(verbatim: summary).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                    }
                }
            }
        }
        .task(id: model) { sampling = Sampling.stored(model: model) }
        .onChange(of: sampling) { _, new in Sampling.store(new, model: model) }
    }

    @ViewBuilder private var fields: some View {
            Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 6) {
                row("Temperature", value: $sampling.temperature, prompt: "0.8", help: "Higher is more varied, lower more predictable; a thinking model may loop when it's low")
                row("Top P", value: $sampling.topP, prompt: "0.95", help: "Only the likeliest words that together make this share")
                GridRow {
                    Text("Top K").gridColumnAlignment(.trailing)
                    TextField("Top K", value: $sampling.topK, format: .number, prompt: Text(verbatim: "40"))
                        .labelsHidden().frame(width: 80).help("Only this many of the likeliest words")
                }
                row("Min P", value: $sampling.minP, prompt: "0.05", help: "Leaves out words less likely than this share of the likeliest; 0 keeps them all")
                row("Repetition Penalty", value: $sampling.repetitionPenalty, prompt: "1.0", help: "Above 1, repeating what was just written is less likely")
                row("Presence Penalty", value: $sampling.presencePenalty, prompt: "0", help: "Above 0, words already used are less likely")
                GridRow {
                    Text("Thinking").gridColumnAlignment(.trailing)
                    Picker("Thinking", selection: $sampling.thinking) {
                        Text("As the model has it").tag(Bool?.none)
                        Text("On").tag(Bool?.some(true))
                        Text("Off").tag(Bool?.some(false))
                    }
                    .labelsHidden()
                    .fixedSize()
                }
            }
            .padding(.top, 4)
            HStack {
                if let recommended = Sampling.recommended(for: model) {
                    Button("As Its Card Recommends") { sampling = recommended }
                        .disabled(sampling == recommended)
                }
                Button("Engine's Defaults") { sampling = Sampling() }
                    .disabled(sampling.isEmpty)
                Spacer()
            }
            .controlSize(.small)
    }

    /// "temperature 1 · top_p 0.95 · min_p 0", or the engine's defaults.
    private var summary: String {
        let parts: [String] = [
            sampling.temperature.map { "temperature \($0.formatted())" }, sampling.topP.map { "top_p \($0.formatted())" },
            sampling.topK.map { "top_k \($0)" }, sampling.minP.map { "min_p \($0.formatted())" },
            sampling.repetitionPenalty.map { "repetition \($0.formatted())" }, sampling.presencePenalty.map { "presence \($0.formatted())" },
            sampling.thinking.map { $0 ? "thinking" : "no thinking" },
        ].compactMap(\.self)
        return parts.isEmpty ? String(localized: "The engine's defaults") : parts.joined(separator: " · ")
    }

    private func row(_ title: LocalizedStringKey, value: Binding<Double?>, prompt: String, help: LocalizedStringKey) -> some View {
        GridRow {
            Text(title).gridColumnAlignment(.trailing)
            TextField(title, value: value, format: .number, prompt: Text(verbatim: prompt))
                .labelsHidden()
                .frame(width: 80)
                .help(help)
        }
    }
}
