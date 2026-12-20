import AppKit
import LocalInference
import StudioArt
import SwiftUI
import Updates

struct LocalModelsSettings: View {
    @Environment(\.openWindow) private var openWindow
    /// The last search, kept while AI Studio runs, so coming back to the page doesn't search and lay it out again.
    @MainActor private static var kept: (key: String, results: [HubModel], next: URL?)?

    /// How many results are shown; more on asking.
    @State private var resultLimit = Self.firstShown
    @AppStorage(ProviderSettings.providerKey) private var providerID = ProviderKind.openAI.rawValue
    @AppStorage(ProviderSettings.modelKey(for: .llamaCpp)) private var llamaModel = ""
    @State private var models: [LocalModel] = []
    @State private var startupFailure: String?
    @AppStorage("llamaCpp.previousModel") private var previousModel = ""
    @State private var removing: LocalModel?
    @State private var query = ""
    @State private var results: [HubModel] = []
    @AppStorage("localModels.sort") private var sort = HubSort.downloads
    /// Hugging Face's next page of the search; nil on the last.
    @State private var nextPage: URL?
    @State private var loadingMore = false
    /// The chosen result's card: dates, base model, languages.
    @State private var card: HubCard?
    @State private var searching = false
    /// The order and query the results are for.
    @State private var searched: String?
    @State private var searchProblem: String?
    @State private var chosen: HubModel?
    @State private var files: [HubFile]?
    @State private var selectedFile = ""
    @State private var revisionInput = ""
    @State private var loadedRevision = ""
    @State private var detailsRequest = UUID()
    @State private var availableBytes: Int64?
    @State private var filesProblem: String?
    /// The chosen result's config, read from Hugging Face.
    @State private var hubSpec: ModelSpec?
    @AppStorage("localModels.onlyFitting") private var onlyFitting = true
    private var downloads: ModelDownloads { ModelDownloads.shared }
    private var llamaInUse: String { llamaModel.isEmpty ? EngineSettings.suggestedGGUF[0] : llamaModel }
    private var isDefault: Bool { providerID == ProviderKind.llamaCpp.rawValue }

    private func isUsed(_ model: LocalModel) -> Bool {
        model.engineModel == llamaInUse || (model.isCached && model.id == llamaInUse)
    }

    enum Tab: String, CaseIterable { case mine, engines, discover }
    @AppStorage("localModels.tab") private var tab = Tab.mine
    /// The model whose sampling is being changed, in its sheet.
    @State private var sampling: SamplingTarget?
    /// A GGUF repository or file typed in, added to the list on Return.
    @State private var otherModel = ""

    struct SamplingTarget: Identifiable {
        let model: String
        var id: String { model }
    }

    var body: some View {
        SectionPage(title: "Local Models", subtitle: "Open models that run on this Mac, privately") {
            VStack(spacing: 0) {
                strip
                    .padding(.horizontal, 12)
                    .frame(height: 40)
                    .studioGlassBar()
                Rectangle().fill(StudioColor.hairline).frame(height: 1)
                // All three stay alive: switching only shows another, so the search's rows aren't laid out again.
                ZStack {
                    page(.mine) {
                        modelsSection
                        agentsSection
                        if !jobs.isEmpty {
                            Section("Downloading") {
                                ForEach(jobs, id: \.id) { job in jobRow(job) }
                            }
                        }
                    }
                    page(.engines) {
                        LocalEngineSection()
                    }
                    page(.discover) {
                        searchSection
                    }
                }
            }
        }
        .task { await reload() }
        .task(id: downloads.finished) { await reload() }
        // llama.cpp downloads its model with the first request: listed once it runs.
        .task(id: LocalEngine.llama.state == .running) { await reload() }
        // Hugging Face is searched once for each query and order; the last search is kept for the next visit.
        .task(id: "\(sort.rawValue) \(query)") {
            let key = "\(sort.rawValue) \(query)"
            guard key != searched else { return }
            if let kept = Self.kept, kept.key == key {
                results = kept.results
                nextPage = kept.next
                searched = key
                return
            }
            await search()
            if !Task.isCancelled, searchProblem == nil {
                searched = key
                Self.kept = (key, results, nextPage)
            }
            #if DEBUG
            // `-StudioModelDetails <id>` searches for that model and opens its details, for screenshots.
            if let id = UserDefaults.standard.string(forKey: "StudioModelDetails") {
                if query.isEmpty { query = id } else if chosen == nil, let model = results.first(where: { $0.id == id }) { choose(model) }
            }
            #endif
        }
        .sheet(item: $sampling) { target in
            SamplingSheet(target: target)
        }
        .confirmationDialog(removing.map { String(localized: "Remove \($0.id)?") } ?? "", isPresented: Binding(get: { removing != nil }, set: { if !$0 { removing = nil } }),
                            presenting: removing) { model in
            Button("Remove \(ByteCountFormatter.string(fromByteCount: model.size, countStyle: .file))", role: .destructive) { remove(model) }
        } message: { _ in
            Text("Its files are deleted from this Mac; it can be downloaded again.")
        }
    }

    private var jobs: [ModelDownloads.Job] { downloads.jobs.values.sorted { $0.id < $1.id } }

    private var strip: some View {
        HStack(spacing: 10) {
            Picker("Section", selection: $tab) {
                Text("My Models").tag(Tab.mine)
                Text(verbatim: "llama.cpp").tag(Tab.engines)
                Text("Hugging Face").tag(Tab.discover)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .fixedSize()
            Spacer()
            if tab == .mine, !jobs.isEmpty {
                Text("Downloading \(jobs.count)").foregroundStyle(.secondary)
            }
        }
        .font(.callout)
        .controlSize(.small)
    }

    private func page(_ which: Tab, @ViewBuilder _ content: () -> some View) -> some View {
        Form { content() }
            .formStyle(.grouped)
            .opacity(tab == which ? 1 : 0)
            .allowsHitTesting(tab == which)
            // A Form is AppKit's scroll view underneath: allowsHitTesting doesn't keep a clear one from taking the
            // clicks, so the shown tab is put on top — under the other two, its Run buttons got no click (the user,
            // 2026-12-11; an accessibility press, which skips hit-testing, worked).
            .zIndex(tab == which ? 1 : 0)
            .accessibilityHidden(tab != which)
    }

    // MARK: My Models

    @ViewBuilder private var modelsSection: some View {
        Section {
            if let startupFailure { Text(verbatim: startupFailure).foregroundStyle(.red).textSelection(.enabled) }
            ForEach(LocalEngine.llama.pendingSwitches) { item in
                HStack {
                    Label("Queued", systemImage: "clock")
                    Text(verbatim: item.model.hasPrefix("/") ? URL(filePath: item.model).lastPathComponent : item.model)
                        .lineLimit(1).truncationMode(.middle).help(item.model)
                    Spacer()
                    Button("Cancel") { LocalEngine.llama.cancelSwitch(item.id) }
                }
            }
            if !previousModel.isEmpty, previousModel != llamaInUse {
                Button("Restore previous model") { run(model: previousModel) }.help(previousModel)
                    .disabled(LocalEngine.llama.pendingSwitches.contains { $0.model == previousModel })
            }
            if models.isEmpty {
                Text("No model on this Mac yet: find one on Hugging Face, or type a GGUF below.").foregroundStyle(.secondary)
            }
            ForEach(models) { model in
                modelRow(model)
            }
            // An engine's model that isn't downloaded yet: it comes down with the first run.
            if pending {
                let current = llamaInUse
                HStack(spacing: 10) {
                    agentsMark(model: current, selected: true)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(verbatim: current).lineLimit(1).truncationMode(.middle)
                        Text("llama.cpp · not downloaded yet: it downloads with the first run").font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer()
                    runOrInstall(model: current)
                }
            }
            HStack {
                TextField("Add a GGUF", text: $otherModel, prompt: Text("owner/name-GGUF, :Q4_K_M after it, or a .gguf file’s path"))
                    .onSubmit {
                        let typed = otherModel.trimmingCharacters(in: .whitespaces)
                        if !typed.isEmpty { llamaModel = typed; otherModel = "" }
                    }
                    .help("A GGUF repository on Hugging Face, :Q4_K_M after it for one quantization, or the path of a .gguf file: llama.cpp runs it")
                Button("Find on Hugging Face…") { tab = .discover }.buttonStyle(.borderless)
            }
        } header: {
            Text("Models on This Mac")
        } footer: {
            Text("Run loads the selected GGUF. The circle marks the default model for agents.")
        }
    }

    private var pending: Bool {
        !models.contains { isUsed($0) }
    }

    /// Whether agents use this model: their default is this engine, and this is the engine's model. A click makes it so.
    private func agentsMark(model: String, selected: Bool) -> some View {
        let forAgents = isDefault && selected
        return Button {
            useForAgents(model: model)
        } label: {
            Image(systemName: forAgents ? "checkmark.circle.fill" : "circle")
                .foregroundStyle(forAgents ? StudioColor.accent : .secondary)
                .frame(width: 18)
                .contentShape(Rectangle())
        }
        .buttonStyle(.borderless)
        .disabled(forAgents || LocalEngine.llama.pendingSwitches.contains { $0.model == model })
        .help(forAgents ? Text("Agents use this model") : Text("Agents use this model: on llama.cpp, unless an agent has its own"))
    }

    /// Makes the model its engine's and the engine the agents' default; a running engine restarts with it.
    private func useForAgents(model: String) {
        if LocalEngine.llama.state == .running || LocalEngine.llama.state == .starting {
            run(model: model, useForAgents: true)
        } else {
            select(model)
            providerID = ProviderKind.llamaCpp.rawValue
        }
    }

    /// Run where the engine is installed, else the way to install it.
    @ViewBuilder private func runOrInstall(model: String) -> some View {
        if ToolUpdates.llama.installed == nil {
            Button("Install llama.cpp…") { tab = .engines }
        } else {
            runButton(model: model)
        }
    }

    /// Agents' engine: which of these, if any, every agent without a model of its own uses.
    private var agentsSection: some View {
        // Said, not set: the default model is chosen in one place, Providers → Default Model. The same picker stood
        // here too (the check of 2026-12-14).
        Section {
            LabeledContent("Agents use by default") {
                HStack(spacing: 10) {
                    if isDefault {
                        Text(verbatim: "llama.cpp · \(llamaInUse)")
                    } else { Text(verbatim: ProviderSettings.provider.title) }

                    Button("Change in Providers…") {
                        UserDefaults.standard.set(ProvidersPage.Part.defaults.rawValue, forKey: "providers.part")
                        SidebarItem.show(.providers, with: openWindow)
                    }
                }
            }
        } footer: {
            Text("Chosen on Providers → Default Model; an agent with a model of its own keeps it: that is set on the Agents page.")
        }
    }

    /// Makes `model` the engine's model and starts the engine with it; Stop when it is the one running.
    @ViewBuilder private func runButton(model: String) -> some View {
        let engine = LocalEngine.llama
        if engine.settings?.model == model, engine.state == .running {
            Text("Running").font(.caption).foregroundStyle(StudioColor.success)
            Button("Stop") { engine.stop() }
        } else if engine.settings?.model == model, engine.state == .starting {
            ProgressView().controlSize(.small)
        } else {
            Button("Run") { run(model: model) }
                .disabled(engine.pendingSwitches.contains { $0.model == model })
        }
    }

    private func select(_ model: String) {
        if llamaInUse != model { previousModel = llamaInUse }
        llamaModel = model
        startupFailure = nil
    }

    private func run(model: String, useForAgents: Bool = false) {
        let settings = EngineSettings(model: model, contextLength: LocalEngineOptions.llamaContext)
        Task {
            guard !LocalEngine.llama.pendingSwitches.contains(where: { $0.model == model }) else { return }
            do {
                _ = try await LocalEngine.llama.endpoint(for: settings, userInitiated: true)
                select(model)
                if useForAgents { providerID = ProviderKind.llamaCpp.rawValue }
            } catch is CancellationError { return } catch { startupFailure = error.localizedDescription }
        }
    }

    private func modelRow(_ model: LocalModel) -> some View {
        let used = isUsed(model)
        // A GGUF is quantized already: its file is what loads.
        let fit = MemoryEstimate.fit(MemoryEstimate.bytes(weights: model.size))
        return HStack(spacing: 10) {
            // The circle was a picture only, and choosing took a Run (the user, 2026-12-13).
            agentsMark(model: model.engineModel, selected: used)
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(verbatim: model.name).fontWeight(used ? .semibold : .regular).lineLimit(1)
                }
                HStack(spacing: 6) {
                    Text(verbatim: model.id)
                    if let revision = model.revision { Text(verbatim: String(revision.prefix(8))).help(revision) }
                    Text(verbatim: "·")
                    Text(ByteCountFormatter.string(fromByteCount: model.size, countStyle: .file))
                    if let quantization = model.quantization {
                        Text(verbatim: "· " + quantization)
                    } else if model.isCached {
                        Text("· downloaded by the engine")
                    }
                    fitLabel(fit)
                }
                .font(.caption)
                .foregroundStyle(.secondary)
            }
            Spacer()
            runOrInstall(model: model.engineModel)
            Menu {
                Button("Sampling…") { sampling = SamplingTarget(model: model.engineModel) }
                Divider()
                Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([model.folder]) }
                Button("Open on Hugging Face") { NSWorkspace.shared.open(ModelHub.site.appending(path: model.id)) }
                Divider()
                Button("Remove…", role: .destructive) { removing = model }
                    .disabled(LocalEngine.llama.pendingSwitches.contains { $0.model == model.engineModel })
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
        case .tight:
            Text("· tight on memory").foregroundStyle(StudioColor.waiting)
                .help("The model needs nearly all of this Mac's free memory: other apps may slow down while it runs.")
        case .tooLarge:
            Text("· too large for this Mac's memory").foregroundStyle(StudioColor.failure)
                .help("The model needs more memory than this Mac has, even quantized.")
        }
    }

    // MARK: Hugging Face

    private var searchSection: some View {
        Section {
            HStack {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                HubSearchField(query: $query)
                if searching { ProgressView().controlSize(.small) }
                Picker("Sort", selection: $sort) {
                    Text("Most Downloaded").tag(HubSort.downloads)
                    Text("Trending").tag(HubSort.trendingScore)
                    Text("Most Liked").tag(HubSort.likes)
                    Text("Recently Updated").tag(HubSort.lastModified)
                }
                .labelsHidden()
                .fixedSize()
            }
            Toggle("Only models that fit this Mac", isOn: $onlyFitting)
                .help("Hides search results that need more memory than this Mac has. Models marked \"tight on memory\" stay: they run, but nearly fill the free memory.")
            if let searchProblem {
                Text(verbatim: searchProblem).font(.caption).foregroundStyle(StudioColor.failure)
            }
            let shown = shown
            ForEach(shown.prefix(resultLimit)) { model in
                // The row and its details are one, so they open together.
                VStack(alignment: .leading, spacing: 10) {
                    resultRow(model)
                    if chosen?.id == model.id {
                        HStack {
                            TextField("Commit hash (blank for latest)", text: $revisionInput)
                                .textFieldStyle(.roundedBorder)
                            Button("Load revision") { loadDetails(model, revision: revisionInput) }
                                .disabled((!revisionInput.isEmpty && !ModelHub.validRevision(revisionInput))
                                          || downloads.jobs[model.id] != nil)
                        }
                    }
                    if chosen?.id == model.id, files != nil || filesProblem != nil {
                        details(model)
                            .transition(.opacity.combined(with: .move(edge: .top)))
                    }
                }
            }
            if resultLimit < Self.mostShown, shown.count > resultLimit || nextPage != nil {
                // More on a press: rows coming by themselves at the end made the form grow, and its layout with it.
                HStack {
                    if loadingMore { ProgressView().controlSize(.small) }
                    Button("Show More") { Task { await showMore() } }
                        .buttonStyle(.borderless)
                        .disabled(loadingMore)
                    Spacer()
                    Text("\(min(resultLimit, shown.count)) of \(shown.count)\(nextPage != nil ? "+" : "")")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
            } else if !shown.isEmpty, !searching {
                Text("\(shown.count) models").font(.caption).foregroundStyle(.secondary)
            } else if shown.isEmpty, !searching, searchProblem == nil {
                Text(onlyFitting && !results.isEmpty ? "None of these fit this Mac." : "Nothing found.").foregroundStyle(.secondary)
            }
        } header: {
            Text("GGUF models on Hugging Face")
        } footer: {
            Text("Choose one GGUF file to download. For split models, use Add a GGUF with the repository ID.")
        }
    }

    /// At most this many results on the page: a form isn't a lazy list, and every row is laid out.
    static let mostShown = 300
    /// Results shown at first and added with each Show More.
    static let firstShown = 12

    /// The results, without those too large for this Mac when asked.
    private var shown: [HubModel] {
        onlyFitting ? results.filter { fit(of: $0) != .tooLarge } : results
    }

    private func fit(of model: HubModel) -> MemoryEstimate.Fit? {
        model.parameters.map { MemoryEstimate.fit(MemoryEstimate.bytes(weights: Int64(Double($0) * 0.57))) }
    }

    private func resultRow(_ model: HubModel) -> some View {
        let here = models.contains { $0.id == model.id }
        return HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(verbatim: model.name).fontWeight(.medium).lineLimit(1).truncationMode(.middle)
                    Text(verbatim: model.owner).font(.caption).foregroundStyle(.secondary)
                    if let size = model.size {
                        Text(verbatim: size).font(.caption.monospacedDigit().weight(.semibold))
                            .padding(.horizontal, 5).background(Capsule().fill(Color.primary.opacity(0.08)))
                    }
                    Text(verbatim: "GGUF").font(.caption)
                    if model.isGated {
                        Label("Access asked", systemImage: "lock").font(.caption).foregroundStyle(StudioColor.waiting)
                    }
                    if here {
                        Label("On this Mac", systemImage: "checkmark.circle.fill").font(.caption).foregroundStyle(StudioColor.success)
                    }
                }
                HStack(spacing: 8) {
                    Label(model.downloads.formatted(.number.notation(.compactName)), systemImage: "arrow.down.circle")
                    Label(model.likes.formatted(.number.notation(.compactName)), systemImage: "heart")
                    if let license = model.license { Text(verbatim: license) }
                    if let fit = fit(of: model) { Text(verbatim: "≈ Q4"); fitLabel(fit) }
                }
                .font(.caption)
                .foregroundStyle(.secondary)
            }
            Spacer()
            if chosen?.id == model.id, files == nil, filesProblem == nil {
                ProgressView().controlSize(.small)
            }
            Button(chosen?.id == model.id ? "Hide" : "Details") { choose(model) }
                .buttonStyle(.borderless)
        }
        .contentShape(Rectangle())
        .onTapGesture { choose(model) }
    }

    @ViewBuilder private func details(_ model: HubModel) -> some View {
        if let files {
            let variants = ModelHub.variants(files)
            let preferred = downloads.jobs[model.id]?.files.first?.path ?? selectedFile
            let context = LocalEngineOptions.llamaContext ?? EngineSettings.llamaDefaultContext
            let cache = hubSpec?.cacheBytes(tokens: context)
            let recommended = MemoryEstimate.recommended(variants, cache: cache)
            let selected = variants.first { $0.path == preferred } ?? recommended ?? variants.min { $0.size < $1.size }
            let total = selected?.size ?? 0
            let memory = MemoryEstimate.bytes(weights: total, cache: cache)
            let fit = MemoryEstimate.fit(memory)
            VStack(alignment: .leading, spacing: 6) {
                if selected == nil {
                    Text("No standalone GGUF file found.").foregroundStyle(.secondary)
                } else if let selected {
                    Picker("GGUF", selection: Binding(get: { selected.path }, set: { selectedFile = $0 })) {
                        ForEach(variants, id: \.path) { file in
                            Text(verbatim: file.path).tag(file.path)
                        }
                    }
                    .disabled(downloads.jobs[model.id] != nil)
                    if let recommended {
                        LabeledContent("Suggested for this Mac") { Text(verbatim: recommended.path).textSelection(.enabled) }
                    }
                    if let cache {
                        LabeledContent("Estimated context cache", value: ByteCountFormatter.string(fromByteCount: cache, countStyle: .memory))
                    } else { Text("Context cache size unknown").font(.caption).foregroundStyle(.secondary) }
                    LabeledContent("Download", value: ByteCountFormatter.string(fromByteCount: total, countStyle: .file))
                    if let availableBytes {
                        LabeledContent("Available disk space", value: ByteCountFormatter.string(fromByteCount: availableBytes, countStyle: .file))
                            .foregroundStyle(availableBytes < total ? StudioColor.failure : .secondary)
                    }
                    if let revision = selected.revision {
                        LabeledContent("Revision") { Text(verbatim: revision).font(.caption.monospaced()).textSelection(.enabled) }
                    }
                    LabeledContent("Memory to run") {
                        HStack(spacing: 6) {
                            Text(verbatim: "≈ " + ByteCountFormatter.string(fromByteCount: memory, countStyle: .memory))
                            Text(verbatim: "· " + String(localized: "this Mac has \(ByteCountFormatter.string(fromByteCount: Int64(ProcessInfo.processInfo.physicalMemory), countStyle: .memory))"))
                                .foregroundStyle(.secondary)
                        }
                    }
                    switch fit {
                    case .fits: EmptyView()
                    case .tight: Text("It will be tight: other apps may slow down while it runs.").font(.caption).foregroundStyle(StudioColor.waiting)
                    case .tooLarge: Text("Too large for this Mac's memory even quantized; a smaller one will do better.").font(.caption).foregroundStyle(StudioColor.failure)
                    }
                    if let hubSpec {
                        ModelSpecView(spec: hubSpec, formats: ModelSpec.formats(files.map(\.path)), license: model.license)
                    }
                    if let card {
                        if !card.baseModels.isEmpty {
                            LabeledContent(card.relation == "finetune" ? "Fine-tuned from" : card.relation == "merge" ? "Merged from" : "Base model") {
                                VStack(alignment: .trailing, spacing: 2) {
                                    ForEach(card.baseModels, id: \.self) { base in
                                        Button(base) { query = base }
                                            .buttonStyle(.link)
                                            .help("Search for it")
                                    }
                                }
                            }
                        }
                        if !card.languages.isEmpty {
                            LabeledContent("Languages") {
                                Text(verbatim: card.languages.map { Locale.current.localizedString(forLanguageCode: $0) ?? $0 }.formatted(.list(type: .and)))
                                    .multilineTextAlignment(.trailing)
                            }
                        }
                        if let modified = card.modified {
                            LabeledContent("Updated") {
                                VStack(alignment: .trailing, spacing: 2) {
                                    Text(modified, format: .dateTime.day().month().year())
                                    if let created = card.created {
                                        Text("published \(created.formatted(.dateTime.day().month().year()))")
                                            .font(.caption).foregroundStyle(.secondary)
                                    }
                                }
                            }
                        }
                    }
                    HStack {
                        Button("Open on Hugging Face") { NSWorkspace.shared.open(ModelHub.site.appending(path: model.id)) }
                        Spacer()
                        if let job = downloads.jobs[model.id] {
                            ProgressView(value: job.fraction).frame(width: 160)
                            Button("Cancel") { downloads.cancel(model.id) }
                        } else if models.contains(where: { $0.id == model.id }) {
                            Text("Downloaded").foregroundStyle(.secondary)
                        } else {
                            Button("Download \(ByteCountFormatter.string(fromByteCount: total, countStyle: .file))") {
                                downloads.download(model.id, files: [selected])
                            }
                            .buttonStyle(.glassProminent)
                            .disabled(model.isGated || revisionInput != loadedRevision)
                            .help(model.isGated ? "Its owner shares it only with those it let in; this download is anonymous" : "Downloads into AI Studio's models folder")
                        }
                    }
                }
            }
            .padding(12)
            .background(Color.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        } else if let filesProblem {
            Text(verbatim: filesProblem).font(.caption).foregroundStyle(StudioColor.failure)
        }
    }

    // MARK: Work

    private func reload() async {
        models = await Task.detached { ModelLibrary.models() }.value
    }

    private func search() async {
        // A moment after the last key.
        // The field hands the text over once typing pauses; a short wait still folds a sort changed right after.
        if !query.isEmpty { try? await Task.sleep(for: .milliseconds(50)) }
        guard !Task.isCancelled else { return }
        searching = true
        defer { searching = false }
        do {
            let page = try await ModelHub.search(query, sort: sort)
            results = page.models
            nextPage = page.next
            resultLimit = Self.firstShown
            searchProblem = nil
            // Enough to show when this Mac's filter leaves few of the first page.
            for _ in 0..<3 where shown.count < resultLimit && nextPage != nil && !Task.isCancelled { await loadMore() }
        } catch is CancellationError {
        } catch {
            guard !Task.isCancelled else { return }
            searchProblem = error.localizedDescription
        }
    }

    /// More of the results: those read already, then Hugging Face's next page.
    private func showMore() async {
        guard !loadingMore, resultLimit < Self.mostShown else { return }
        if shown.count > resultLimit {
            resultLimit += Self.firstShown
            return
        }
        await loadMore()
        resultLimit += Self.firstShown
        Self.kept = searched.map { ($0, results, nextPage) }
    }

    private func loadMore() async {
        guard let next = nextPage, !loadingMore else { return }
        loadingMore = true
        defer { loadingMore = false }
        do {
            let page = try await ModelHub.next(next)
            let known = Set(results.map(\.id))
            results += page.models.filter { !known.contains($0.id) }
            nextPage = page.next
        } catch {
            searchProblem = error.localizedDescription
        }
    }

    /// Opens a result's details once its files, config and card are read, so they open in one movement.
    private func choose(_ model: HubModel) {
        guard chosen?.id != model.id else {
            withAnimation(.snappy) { chosen = nil }
            return
        }
        revisionInput = downloads.jobs[model.id]?.files.first?.revision ?? ""
        loadDetails(model, revision: revisionInput)
    }

    private func loadDetails(_ model: HubModel, revision: String) {
        let request = UUID()
        detailsRequest = request
        loadedRevision = revision
        withAnimation(.snappy) {
            chosen = model
            selectedFile = ""
            files = nil
            filesProblem = nil
        }
        hubSpec = nil
        availableBytes = nil
        Task {
            let available = await Task.detached {
                try? FileManager.default.temporaryDirectory.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]).volumeAvailableCapacityForImportantUsage
            }.value
            if chosen?.id == model.id { availableBytes = available }
        }
        card = nil
        Task {
            do {
                let snapshot = try await ModelHub.snapshot(of: model.id, revision: revision.isEmpty ? nil : revision)
                guard chosen?.id == model.id, request == detailsRequest else { return }
                withAnimation(.snappy) {
                    var config = snapshot.spec
                    if revision.isEmpty, let count = model.parameters { config?.parameters = count }
                    hubSpec = config
                    card = snapshot.card
                    files = snapshot.files
                }
            } catch {
                guard chosen?.id == model.id, request == detailsRequest else { return }
                filesProblem = error.localizedDescription
            }
        }
    }

    private func retry(_ id: String) {
        guard let job = downloads.jobs[id] else { return }
        downloads.dismiss(id)
        downloads.download(id, files: job.files)
    }

    private func remove(_ model: LocalModel) {
        guard !LocalEngine.llama.pendingSwitches.contains(where: { $0.model == model.engineModel }) else { return }
        if isUsed(model) {
            LocalEngine.llama.stop()
            if model.localFile != nil { llamaModel = "" }
        }
        do {
            try ModelLibrary.remove(model)
            if previousModel == model.engineModel { previousModel = "" }
        } catch {
            searchProblem = error.localizedDescription
        }
        Task { await reload() }
    }
}

/// The Hugging Face search's field, with its own text: typing redraws the field alone, and the page — its results,
/// their fit to this Mac — takes the text once typing pauses. Bound to the page's query, each key redrew them all.
private struct HubSearchField: View {
    @Binding var query: String
    @State private var text = ""
    @State private var handing: Task<Void, Never>?

    var body: some View {
        TextField("Search", text: $text, prompt: Text("Qwen3, Mistral, Gemma, Phi…"))
            .textFieldStyle(.plain)
            .labelsHidden()
            .onAppear { text = query }
            .onChange(of: text) { _, typed in
                handing?.cancel()
                handing = Task {
                    try? await Task.sleep(for: .milliseconds(300))
                    guard !Task.isCancelled else { return }
                    if query != typed { query = typed }
                }
            }
            // A query set from elsewhere — a model's base named in its details — shows in the field.
            .onChange(of: query) { _, given in if given != text { text = given } }
            .onSubmit {
                handing?.cancel()
                if query != text { query = text }
            }
    }
}

/// A model's sampling — temperature and the rest — sent with every request to it; on the model, as it is the model's.
private struct SamplingSheet: View {
    let target: LocalModelsSettings.SamplingTarget
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(verbatim: String(localized: "Sampling · \((target.model as NSString).lastPathComponent)"))
                .font(.title3.weight(.semibold))
                .padding([.horizontal, .top], 20)
            Form {
                Section {
                    SamplingEditor(model: target.model, inline: true)
                } footer: {
                    Text("Sent with every request to this model; an empty value leaves the engine's own.")
                }
            }
            .formStyle(.grouped)
            HStack {
                Spacer()
                Button("Done") { dismiss() }.buttonStyle(.glass).keyboardShortcut(.defaultAction)
            }
            .padding([.horizontal, .bottom], 20)
        }
        .frame(width: 480)
    }
}
