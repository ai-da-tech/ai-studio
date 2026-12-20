import LocalInference
import Store
import SwiftUI
import UniformTypeIdentifiers

struct AdapterTrainingSheet: View {
    let dataset: ProjectDataset
    @Environment(\.dismiss) private var dismiss
    @State private var model: URL?
    @State private var library: [URL] = []
    @State private var comparing = false
    @State private var activating = false
    @State private var loadingAdapter = false
    @State private var destination: URL?
    @State private var depth = AdapterTraining.Depth.output
    @State private var blocks = false
    @State private var epochs = 1
    @State private var rank = 8
    @State private var iterations = 100
    @State private var confirming = false
    @State private var job: Task<Void, Never>?
    @State private var log = ""
    @State private var result: URL?
    @State private var failure: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Picker("Training mode", selection: $blocks) {
                Text("Train a LoRA adapter").tag(false)
                Text("Transformer blocks (experimental)").tag(true)
            }.pickerStyle(.segmented).disabled(job != nil)
                .onChange(of: blocks) { result = nil; failure = nil; log = "" }
            if blocks {
                Text("Local generation pauses during training.").font(.caption).foregroundStyle(.secondary)
                Text("CPU backpropagation for small F32 Llama models only (up to 1 GiB). Saves a new GGUF. Some tensors stay frozen. Uses train.jsonl as plain dialogue text, including prompts.")
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                Text("Training runs on this Mac and preserves the base weights. Local generation pauses while llama.cpp prepares examples.")
                    .fixedSize(horizontal: false, vertical: true)
            }
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    selection("Base GGUF…", value: $model, gguf: true)
                    if !library.isEmpty {
                        Menu("My Models") {
                            ForEach(library, id: \.self) { file in
                                Button { model = file; result = nil; failure = nil } label: {
                                    Text(verbatim: file.lastPathComponent)
                                }
                            }
                        }.fixedSize()
                    }
                }
                selection("Output folder…", value: $destination, directory: true)
                if blocks {
                    Stepper("Epochs: \(epochs)", value: $epochs, in: 1...5)
                } else {
                    Picker("Layers", selection: $depth) {
                        Text("Output only").tag(AdapterTraining.Depth.output)
                        Text("Last two + output").tag(AdapterTraining.Depth.lastTwo)
                        Text("All supported + output").tag(AdapterTraining.Depth.allSupported)
                        Text("Attention gradients + output (experimental)").tag(AdapterTraining.Depth.gradient)
                    }.pickerStyle(.menu)
                    if depth == .gradient {
                        Text("Estimates gradients for both rank-4 attention matrices in all supported blocks. Three steps use the entire training set and reload the model several times.")
                            .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    } else if depth == .allSupported {
                        Text("Fits the supported attention output projections in two groups on up to four examples. Only groups that reduce training loss are saved.")
                            .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    } else if depth == .lastTwo {
                        Text("Tunes the last two attention projections on up to four examples before fitting the output layer. This takes additional passes.")
                            .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    }
                    HStack {
                        Picker("Output rank", selection: depth == .gradient ? .constant(4) : $rank) {
                            ForEach([4, 8, 16, 32, 64], id: \.self) { Text(verbatim: String($0)).tag($0) }
                        }.frame(width: 145).disabled(depth == .gradient)
                        Spacer()
                        Stepper("Iterations: \(iterations)", value: $iterations, in: 10...10000, step: 10)
                    }
                    Text("The model learns from train.jsonl. Validation selects the checkpoint. The test set stays separate.")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }.disabled(job != nil)
            Divider()
            ScrollView {
                Text(verbatim: log).font(.caption.monospaced()).textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }.defaultScrollAnchor(.bottom).frame(minHeight: 75)
            if let failure {
                Text(verbatim: failure).foregroundStyle(.red).lineLimit(4).textSelection(.enabled)
            }
            if blocks, let result, job == nil {
                Button("Show trained model in Finder") { NSWorkspace.shared.activateFileViewerSelecting([result]) }
            } else if let result, let model, job == nil {
                HStack {
                    Button("Show adapter in Finder") { NSWorkspace.shared.activateFileViewerSelecting([result]) }
                    Spacer()
                    Button("Use model and adapter…") { activating = true }
                        .alert("Change the local model?", isPresented: $activating) {
                            Button("Apply") { activate(model: model, adapter: result) }
                            Button("Cancel", role: .cancel) {}
                        } message: {
                            Text("Use \(model.lastPathComponent) with the trained adapter for future local requests? This replaces the current adapter selection for this model.")
                        }
                }
            }
            HStack {
                if let job {
                    ProgressView().controlSize(.small)
                    if loadingAdapter { Text("Checking adapter…") } else { Text("Preparing and training…") }
                    Spacer()
                    Button("Stop", role: .destructive) { job.cancel() }.disabled(job.isCancelled)
                } else {
                    Button("Close") { dismiss() }.keyboardShortcut(.cancelAction)
                    Spacer()
                    if !blocks {
                        Button("Compare on test set…") { comparing = true }.disabled(model == nil)
                    }
                    Button("Start training…") { confirming = true }
                        .disabled(model == nil || destination == nil)
                }
            }
        }
        .padding(20).frame(minWidth: 590, idealWidth: 620, minHeight: 590, idealHeight: 630)
        .task {
            library = await Task.detached {
                ModelLibrary.models().compactMap { $0.localFile ?? ProfileFiles.localFile($0.engineModel, cache: LocalEngine.llamaModelsFolder) }
            }.value
            let selected = UserDefaults.standard.string(forKey: ProviderSettings.modelKey(for: .llamaCpp)) ?? ""
            if model == nil { model = library.first { $0.path == selected } }
        }
        .sheet(isPresented: $comparing) {
            if let model { AdapterEvaluationSheet(dataset: dataset, model: model, adapter: result) }
        }
        .interactiveDismissDisabled(job != nil)
        .onDisappear { job?.cancel() }
        .alert("Start local training?", isPresented: $confirming) {
            Button("Run") { start() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text(verbatim: [model, destination].compactMap { $0?.path }.joined(separator: "\n"))
        }
    }

    private func selection(_ title: LocalizedStringKey, value: Binding<URL?>, gguf: Bool = false, directory: Bool = false) -> some View {
        HStack {
            Button(title) {
                let panel = NSOpenPanel()
                panel.canChooseDirectories = directory
                panel.canChooseFiles = !directory
                panel.canCreateDirectories = directory
                if gguf { panel.directoryURL = LocalEngine.llamaModelsFolder }
                if gguf, let type = UTType(filenameExtension: "gguf") { panel.allowedContentTypes = [type] }
                guard panel.runModal() == .OK, let url = panel.url else { return }
                value.wrappedValue = url
                result = nil
                failure = nil
            }.frame(width: 180, alignment: .leading)
            if let file = value.wrappedValue {
                Text(verbatim: file.path).lineLimit(1).truncationMode(.middle).help(file.path)
            }
        }
    }

    private func activate(model: URL, adapter: URL) {
        guard job == nil else { return }
        let key = model.path(percentEncoded: false)
        let modelKey = ProviderSettings.modelKey(for: .llamaCpp)
        let adapterKey = EngineSettings.adapterKey(key)
        let defaults = UserDefaults.standard
        let priorModel = defaults.string(forKey: modelKey)
        let priorAdapter = defaults.string(forKey: adapterKey)
        loadingAdapter = true
        failure = nil
        job = Task {
            defer { job = nil; loadingAdapter = false }
            do {
                var settings = EngineSettings(model: key, contextLength: LocalEngineOptions.llamaContext)
                settings.adapter = adapter.path(percentEncoded: false)
                _ = try await LocalEngine.llama.endpoint(for: settings, reload: true)
                try Task.checkCancellation()
                guard priorModel == defaults.string(forKey: modelKey), priorAdapter == defaults.string(forKey: adapterKey) else {
                    throw EngineError(String(localized: "Settings changed during the check. Try again."))
                }
                defaults.set(settings.adapter, forKey: adapterKey)
                defaults.set(key, forKey: modelKey)
                dismiss()
            } catch { failure = error.localizedDescription }
        }
    }

    private func start() {
        guard job == nil, let model, let destination else { return }
        let training = AdapterTraining(model: model, iterations: iterations, rank: depth == .gradient ? 4 : rank, depth: depth)
        log = ""
        result = nil
        failure = nil
        job = Task {
            defer { job = nil }
            do {
                if blocks {
                    let stream = AsyncStream<String>.makeStream(bufferingPolicy: .bufferingNewest(16))
                    let consumer = Task { @MainActor in
                        for await text in stream.stream {
                            log = String((log + text).suffix(16000))
                            try? await Task.sleep(for: .milliseconds(100))
                        }
                    }
                    defer { stream.continuation.finish(); consumer.cancel() }
                    result = try await BlockTraining.train(model: model, train: dataset.files[0],
                                                           destination: destination, epochs: epochs) { text in
                        stream.continuation.yield(text)
                    }
                    return
                }
                result = try await training.run(train: dataset.files[0], validation: dataset.files[1], in: destination) { text in
                    await MainActor.run { log = String((log + text).suffix(16000)) }
                }
            } catch {
                failure = Task.isCancelled ? String(localized: "Training cancelled.") : error.localizedDescription
            }
        }
    }
}
