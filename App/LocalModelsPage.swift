import AppKit
import LocalInference
import StudioArt
import SwiftUI

/// Settings → Models on this Mac, as LM Studio has it: the models downloaded here — use one, remove one — the
/// downloads going on, Hugging Face searched for more with what each needs of this Mac's memory, and the engine
/// that runs them with how it loads them.
struct LocalModelsSettings: View {
    @AppStorage(ProviderSettings.providerKey) private var providerID = ProviderKind.openAI.rawValue
    @AppStorage(ProviderSettings.modelKey(for: .localEngine)) private var engineModel = ""
    @AppStorage(LocalEngineOptions.quantizationKey) private var quantization = "4"
    @State private var models: [LocalModel] = []
    @State private var removing: LocalModel?
    @State private var query = ""
    @State private var results: [HubModel] = []
    @State private var searching = false
    @State private var searchProblem: String?
    @State private var chosen: HubModel?
    @State private var files: [HubFile]?
    @State private var filesProblem: String?
    @AppStorage("localModels.onlyFitting") private var onlyFitting = true
    private var downloads: ModelDownloads { ModelDownloads.shared }
    private var engine: LocalEngine { LocalEngine.shared }

    private var inUse: String { engineModel.isEmpty ? ProviderSettings.model(for: .localEngine) : engineModel }
    private var isDefault: Bool { providerID == ProviderKind.localEngine.rawValue }
    private var quantizationValue: String? { quantization.isEmpty ? nil : quantization }

    var body: some View {
        Form {
            Section {
                if models.isEmpty && downloads.jobs.isEmpty {
                    Text("No models yet: find one below and download it.").foregroundStyle(.secondary)
                }
                ForEach(models) { model in modelRow(model) }
                ForEach(downloads.jobs.values.sorted { $0.id < $1.id }, id: \.id) { job in jobRow(job) }
            } header: {
                Text("On this Mac")
            } footer: {
                Text("“Use” makes it the model agents run here when “On this Mac · mistral.rs” is their provider — and that the default provider. An agent can have it as its own on the Agents page.")
            }
            searchSection
            LocalEngineSection(model: inUse, isDefault: isDefault)
        }
        .formStyle(.grouped)
        .task { await reload() }
        .task(id: downloads.finished) { await reload() }
        .task(id: query) {
            await search()
            #if DEBUG
            // `-StudioModelDetails <id>` searches for that model and opens its details, for screenshots.
            if let id = UserDefaults.standard.string(forKey: "StudioModelDetails") {
                if query.isEmpty { query = id } else if chosen == nil, let model = results.first(where: { $0.id == id }) { choose(model) }
            }
            #endif
        }
        .confirmationDialog(removing.map { String(localized: "Remove \($0.id)?") } ?? "", isPresented: Binding(get: { removing != nil }, set: { if !$0 { removing = nil } }),
                            presenting: removing) { model in
            Button("Remove \(ByteCountFormatter.string(fromByteCount: model.size, countStyle: .file))", role: .destructive) { remove(model) }
        } message: { _ in
            Text("Its files are deleted from this Mac; it can be downloaded again.")
        }
    }

    // MARK: On this Mac

    private func modelRow(_ model: LocalModel) -> some View {
        let used = model.engineModel == inUse
        let fit = MemoryEstimate.fit(MemoryEstimate.bytes(weights: model.size, quantization: quantizationValue))
        return HStack(spacing: 10) {
            Image(systemName: "cube.box").foregroundStyle(used ? StudioColor.accent : .secondary)
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(verbatim: model.name).fontWeight(used ? .semibold : .regular)
                    if used {
                        Text(isDefault ? "In use" : "Chosen").font(.caption2).foregroundStyle(StudioColor.accent)
                            .padding(.horizontal, 5).background(Capsule().fill(StudioColor.accent.opacity(0.15)))
                    }
                }
                HStack(spacing: 6) {
                    Text(verbatim: model.id)
                    Text(verbatim: "·")
                    Text(ByteCountFormatter.string(fromByteCount: model.size, countStyle: .file))
                    if model.isCached { Text("· downloaded by the engine") }
                    fitLabel(fit)
                }
                .font(.caption)
                .foregroundStyle(.secondary)
            }
            Spacer()
            if used, engine.state == .running { Text("Running").font(.caption).foregroundStyle(StudioColor.success) }
            Button("Use") { use(model) }
                .disabled(used && isDefault)
            Menu {
                Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([model.folder]) }
                Button("Open on Hugging Face") { NSWorkspace.shared.open(ModelHub.site.appending(path: model.id)) }
                Divider()
                Button("Remove…", role: .destructive) { removing = model }
            } label: {
                Image(systemName: "ellipsis.circle")
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
        }
    }

    private func jobRow(_ job: ModelDownloads.Job) -> some View {
        HStack(spacing: 10) {
            Image(systemName: "arrow.down.circle").foregroundStyle(StudioColor.accent)
            VStack(alignment: .leading, spacing: 4) {
                Text(verbatim: job.id)
                switch job.state {
                case .downloading:
                    ProgressView(value: job.fraction)
                    Text(verbatim: "\(ByteCountFormatter.string(fromByteCount: job.done, countStyle: .file)) / \(ByteCountFormatter.string(fromByteCount: job.total, countStyle: .file))")
                        .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                case .checking:
                    ProgressView(value: job.fraction)
                    Text("Checking what was downloaded…").font(.caption).foregroundStyle(.secondary)
                case .failed(let message):
                    Text(verbatim: message).font(.caption).foregroundStyle(StudioColor.failure).textSelection(.enabled)
                }
            }
            Spacer()
            if case .failed = job.state {
                Button("Try Again") { retry(job.id) }
                Button("Dismiss") { downloads.dismiss(job.id) }
            } else {
                Button("Cancel") { downloads.cancel(job.id) }
            }
        }
    }

    @ViewBuilder private func fitLabel(_ fit: MemoryEstimate.Fit) -> some View {
        switch fit {
        case .fits: EmptyView()
        case .tight: Text("· tight on memory").foregroundStyle(StudioColor.waiting)
        case .tooLarge: Text("· too large for this Mac's memory").foregroundStyle(StudioColor.failure)
        }
    }

    // MARK: Hugging Face

    private var searchSection: some View {
        Section {
            HStack {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                TextField("Search", text: $query, prompt: Text("Qwen3, Mistral, Gemma, Phi…"))
                    .textFieldStyle(.plain)
                    .labelsHidden()
                if searching { ProgressView().controlSize(.small) }
            }
            Toggle("Only models that fit this Mac", isOn: $onlyFitting)
            if let searchProblem {
                Text(verbatim: searchProblem).font(.caption).foregroundStyle(StudioColor.failure)
            }
            ForEach(shown) { model in
                resultRow(model)
                if chosen?.id == model.id { details(model) }
            }
        } header: {
            Text("Find on Hugging Face")
        } footer: {
            Text("Models that generate text, with weights in safetensors, most downloaded first. The engine quantizes them as it loads them, so a 16-bit model of 8B parameters needs about 6 GB at 4 bits.")
        }
    }

    /// The results, without those too large for this Mac when asked.
    private var shown: [HubModel] {
        onlyFitting ? results.filter { fit(of: $0) != .tooLarge } : results
    }

    private func fit(of model: HubModel) -> MemoryEstimate.Fit? {
        model.parameters.map { MemoryEstimate.fit(MemoryEstimate.bytes(parameters: $0, quantization: quantizationValue)) }
    }

    private func resultRow(_ model: HubModel) -> some View {
        let here = models.contains { $0.id == model.id }
        return HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(verbatim: model.name).fontWeight(.medium)
                    Text(verbatim: model.owner).font(.caption).foregroundStyle(.secondary)
                    if let size = model.size {
                        Text(verbatim: size).font(.caption.monospacedDigit().weight(.semibold))
                            .padding(.horizontal, 5).background(Capsule().fill(Color.primary.opacity(0.08)))
                    }
                    if model.isGated {
                        Label("Access asked", systemImage: "lock").font(.caption2).foregroundStyle(StudioColor.waiting)
                    }
                    if here {
                        Label("On this Mac", systemImage: "checkmark.circle.fill").font(.caption2).foregroundStyle(StudioColor.success)
                    }
                }
                HStack(spacing: 8) {
                    Label(model.downloads.formatted(.number.notation(.compactName)), systemImage: "arrow.down.circle")
                    Label(model.likes.formatted(.number.notation(.compactName)), systemImage: "heart")
                    if let license = model.license { Text(verbatim: license) }
                    if let fit = fit(of: model) { fitLabel(fit) }
                }
                .font(.caption)
                .foregroundStyle(.secondary)
            }
            Spacer()
            Button(chosen?.id == model.id ? "Hide" : "Details") { choose(model) }
                .buttonStyle(.borderless)
        }
        .contentShape(Rectangle())
        .onTapGesture { choose(model) }
    }

    @ViewBuilder private func details(_ model: HubModel) -> some View {
        if let files {
            let needed = ModelHub.needed(files)
            let total = needed.reduce(Int64(0)) { $0 + $1.size }
            let memory = MemoryEstimate.bytes(weights: ModelHub.weightsSize(needed), quantization: quantizationValue)
            let fit = MemoryEstimate.fit(memory)
            VStack(alignment: .leading, spacing: 6) {
                if needed.isEmpty {
                    Text("This model has no weights in safetensors, which the engine loads.").foregroundStyle(.secondary)
                } else {
                    LabeledContent("Download", value: ByteCountFormatter.string(fromByteCount: total, countStyle: .file))
                    LabeledContent("Memory to run") {
                        HStack(spacing: 6) {
                            Text(verbatim: "≈ " + ByteCountFormatter.string(fromByteCount: memory, countStyle: .memory))
                            Text(quantizationValue.map { String(localized: "at \($0) bits") } ?? String(localized: "as it is"))
                                .foregroundStyle(.secondary)
                            Text(verbatim: "· " + String(localized: "this Mac has \(ByteCountFormatter.string(fromByteCount: Int64(ProcessInfo.processInfo.physicalMemory), countStyle: .memory))"))
                                .foregroundStyle(.secondary)
                        }
                    }
                    switch fit {
                    case .fits: EmptyView()
                    case .tight: Text("It will be tight: other apps may slow down while it runs.").font(.caption).foregroundStyle(StudioColor.waiting)
                    case .tooLarge: Text("Too large for this Mac's memory even quantized; a smaller one will do better.").font(.caption).foregroundStyle(StudioColor.failure)
                    }
                    HStack {
                        Button("Open on Hugging Face") { NSWorkspace.shared.open(ModelHub.site.appending(path: model.id)) }
                        Spacer()
                        if downloads.jobs[model.id] != nil {
                            Text("Downloading…").foregroundStyle(.secondary)
                        } else if models.contains(where: { $0.id == model.id && !$0.isCached }) {
                            Text("Downloaded").foregroundStyle(.secondary)
                        } else {
                            Button("Download \(ByteCountFormatter.string(fromByteCount: total, countStyle: .file))") {
                                downloads.download(model.id, files: files)
                            }
                            .buttonStyle(.borderedProminent)
                            .disabled(model.isGated)
                            .help(model.isGated ? "Its owner shares it only with those it let in; this download is anonymous" : "Downloads into AI Studio's models folder")
                        }
                    }
                }
            }
            .padding(.leading, 12)
        } else if let filesProblem {
            Text(verbatim: filesProblem).font(.caption).foregroundStyle(StudioColor.failure).padding(.leading, 12)
        } else {
            ProgressView().controlSize(.small).padding(.leading, 12)
        }
    }

    // MARK: Work

    private func reload() async {
        models = await Task.detached { ModelLibrary.models() }.value
    }

    private func search() async {
        // A moment after the last key.
        if !query.isEmpty { try? await Task.sleep(for: .milliseconds(350)) }
        guard !Task.isCancelled else { return }
        searching = true
        defer { searching = false }
        do {
            results = try await ModelHub.search(query)
            searchProblem = nil
        } catch is CancellationError {
        } catch {
            guard !Task.isCancelled else { return }
            searchProblem = error.localizedDescription
        }
    }

    private func choose(_ model: HubModel) {
        guard chosen?.id != model.id else {
            chosen = nil
            return
        }
        chosen = model
        files = nil
        filesProblem = nil
        Task {
            do {
                let read = try await ModelHub.files(of: model.id)
                if chosen?.id == model.id { files = read }
            } catch {
                if chosen?.id == model.id { filesProblem = error.localizedDescription }
            }
        }
    }

    private func retry(_ id: String) {
        downloads.dismiss(id)
        Task {
            do { downloads.download(id, files: try await ModelHub.files(of: id)) } catch { searchProblem = error.localizedDescription }
        }
    }

    private func use(_ model: LocalModel) {
        engineModel = model.engineModel
        providerID = ProviderKind.localEngine.rawValue
        engine.stop()
    }

    private func remove(_ model: LocalModel) {
        if model.engineModel == inUse { engine.stop() }
        do {
            try ModelLibrary.remove(model)
        } catch {
            searchProblem = error.localizedDescription
        }
        Task { await reload() }
    }
}
