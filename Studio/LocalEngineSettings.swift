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
    static let llamaContextKey = "llamaCpp.contextLength"

    /// llama.cpp's context: 0 or none is its default, 32K.
    static var llamaContext: Int? {
        let stored = UserDefaults.standard.integer(forKey: llamaContextKey)
        return stored > 0 ? stored : nil
    }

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
    var kind = EngineKind.mistralrs
    let model: String
    let isDefault: Bool
    private var updates: ToolUpdates { kind == .llamacpp ? ToolUpdates.llama : ToolUpdates.engine }
    private var engine: LocalEngine { LocalEngine.engine(kind) }
    @AppStorage(LocalEngineOptions.quantizationKey) private var quantization = "4"
    @AppStorage(LocalEngineOptions.contextKey) private var mistralContext = 0
    @AppStorage(LocalEngineOptions.llamaContextKey) private var llamaContext = 0
    /// llama.cpp's model, typed or picked: a GGUF repository on Hugging Face or a `.gguf` file.
    @AppStorage(ProviderSettings.modelKey(for: .llamaCpp)) private var llamaModel = ""
    @AppStorage(ProviderSettings.modelKey(for: .localEngine)) private var engineModel = ""
    /// This engine's models on this Mac.
    @State private var downloaded: [LocalModel] = []
    /// A GGUF repository or file typed in, made the model on Return.
    @State private var otherModel = ""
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
                                .font(.caption.monospaced())
                                .textSelection(.enabled)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        .defaultScrollAnchor(.bottom)
                        .frame(height: 140)
                    }
                }
            } header: {
                Text("Engine")
            } footer: {
                if kind == .llamacpp {
                    Text("llama.cpp runs GGUF models — quantized ahead, as the mixture-of-experts models that are fast on a laptop are published. Its provider is “On this Mac · llama.cpp”: pick it for an agent on the Agents page. The model downloads with the first request; one engine holds a model at a time.")
                } else {
                    Text("mistral.rs runs the models on Apple silicon's GPU, privately and offline. It starts with the first request, with the model in use and the quantization and context below, and stops when AI Studio quits.")
                }
            }
            if updates.installed != nil {
                Section {
                    // The models this engine has here, then those suggested for it, which download with the first
                    // run: one pop-up list, not a field with a menu beside it (the user, 2026-12-11).
                    Picker("Model", selection: Binding(get: { runModel }, set: { if kind == .llamacpp { llamaModel = $0 } else { engineModel = $0 } })) {
                        let here = downloaded.map(\.engineModel)
                        if !here.isEmpty {
                            Section("On this Mac") {
                                ForEach(here, id: \.self) { Text(verbatim: $0).tag($0) }
                            }
                        }
                        let suggested = (kind == .llamacpp ? EngineSettings.suggestedGGUF : EngineSettings.suggestedModels).filter { !here.contains($0) }
                        Section("Downloads with the first run") {
                            ForEach(suggested, id: \.self) { Text(verbatim: $0).tag($0) }
                        }
                        let current = runModel
                        if !here.contains(current), !suggested.contains(current) {
                            Text(verbatim: current).tag(current)
                        }
                    }
                    if kind == .llamacpp {
                        TextField("Other Model", text: $otherModel, prompt: Text("owner/name-GGUF, :Q4_K_M after it, or a .gguf file’s path"))
                            .onSubmit {
                                let typed = otherModel.trimmingCharacters(in: .whitespaces)
                                if !typed.isEmpty { llamaModel = typed; otherModel = "" }
                            }
                            .help("A GGUF repository on Hugging Face, :Q4_K_M after it for one quantization, or the path of a .gguf file")
                    } else {
                        Picker("Quantization", selection: $quantization) {
                            Text("4-bit").tag("4")
                            Text("8-bit").tag("8")
                            Text("The model's own weights").tag("")
                        }
                    }
                    Picker("Context", selection: kind == .llamacpp ? $llamaContext : $mistralContext) {
                        Text(kind == .llamacpp ? "32K" : "As the model and memory allow").tag(0)
                        ForEach([8192, 16384, 32768, 65536, 131072], id: \.self) { length in
                            Text(verbatim: "\(length / 1024)K").tag(length)
                        }
                    }
                } header: {
                    Text("Model and Loading")
                } footer: {
                    Text("A change here stops the engine; the next request starts it again with the new settings.")
                }
                Section {
                    SamplingEditor(engine: kind, model: runModel, inline: true)
                } header: {
                    Text(verbatim: String(localized: "Sampling · \((runModel as NSString).lastPathComponent)"))
                } footer: {
                    Text("Sent with every request to this model; an empty value leaves the engine's own.")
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
            // Not installed: what there is to install, from GitHub.
            if updates.installed == nil, updates.state == .idle { await updates.check(quietly: true) }
            await refreshModelsSize()
            let kind = kind
            downloaded = await Task.detached { ModelLibrary.models().filter { $0.engine == kind } }.value
        }
        .onChange(of: engineModel) { if kind == .mistralrs { engine.stop() } }
        .onChange(of: llamaModel) { if kind == .llamacpp { engine.stop() } }
        .onChange(of: quantization) { if kind == .mistralrs { engine.stop() } }
        .onChange(of: mistralContext) { if kind == .mistralrs { engine.stop() } }
        .onChange(of: llamaContext) { if kind == .llamacpp { engine.stop() } }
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

    private var modelsFolder: URL { kind == .llamacpp ? LocalEngine.llamaModelsFolder : LocalEngine.modelsFolder }

    /// The model this engine runs: the one in use for mistral.rs, the one typed here for llama.cpp.
    private var runModel: String {
        kind == .llamacpp ? (llamaModel.isEmpty ? EngineSettings.suggestedGGUF[0] : llamaModel) : (engineModel.isEmpty ? model : engineModel)
    }

    private var settings: EngineSettings {
        kind == .llamacpp
            ? EngineSettings(model: runModel, quantization: nil, contextLength: LocalEngineOptions.llamaContext)
            : EngineSettings(model: runModel, quantization: LocalEngineOptions.quantization, contextLength: LocalEngineOptions.contextLength)
    }

    private func runCheck() async {
        checking = true
        checkError = nil
        defer { checking = false }
        do {
            let backend = kind == .llamacpp
                ? LocalEngineBackend(engine: .llamacpp, quantization: nil, contextLength: LocalEngineOptions.llamaContext)
                : LocalEngineBackend(quantization: LocalEngineOptions.quantization, contextLength: LocalEngineOptions.contextLength)
            check = try await ModelCheck.run(backend, model: runModel)
        } catch {
            check = nil
            checkError = error.localizedDescription
        }
        await refreshModelsSize()
    }

    private func refreshModelsSize() async {
        let folder = modelsFolder
        let mistral = kind == .mistralrs
        // mistral.rs's folder holds llama.cpp's: each counts its own.
        modelsSize = await Task.detached {
            Self.size(of: folder) - (mistral ? Self.size(of: LocalEngine.llamaModelsFolder) : 0)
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
    let engine: EngineKind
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
        .task(id: model) { sampling = Sampling.stored(engine, model: model) }
        .onChange(of: sampling) { _, new in Sampling.store(new, engine, model: model) }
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
