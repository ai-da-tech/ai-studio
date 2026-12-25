import AppKit
import LocalInference
import Observation
import Store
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

/// Providers → On this Mac: the engine that runs models on this Mac — installed and updated from its releases — the
/// way it loads them, whether it runs, and how a model does there.
struct LocalEngineSection: View {
    private var updates: ToolUpdates { ToolUpdates.llama }
    private var engine: LocalEngine { LocalEngine.llama }
    @AppStorage("llamaCpp.idleMinutes") private var idleMinutes = 0
    @AppStorage(LocalEngineOptions.llamaContextKey) private var llamaContext = 0
    /// llama.cpp's model, typed or picked: a GGUF repository on Hugging Face or a `.gguf` file.
    @AppStorage(ProviderSettings.modelKey(for: .llamaCpp)) private var llamaModel = ""
    @State private var checking = false
    @State private var hashing = false
    @State private var profileResults: (profile: CheckedProfile, saved: ModelCheck, current: ModelCheck)?
    @State private var comparison: (base: ModelCheck, adapted: ModelCheck)?
    @AppStorage("llamaCpp.checkedProfiles") private var profiles = Data()
    @State private var restored: CheckedProfile?
    @State private var includeEngine = false
    @State private var archiveFolder: URL?
    @State private var candidate: CheckedProfile?
    @State private var trainingDataset: ProjectDataset?
    @State private var comparingContext = false
    @State private var readingDataset = false
    @State private var testPrompt = ""
    @State private var adapterPath: String?
    @AppStorage("llamaCpp.measurements") private var measurements = Data()
    @State private var check: ModelCheck?
    @State private var checkError: String?
    @State private var showsLog = false
    @State private var modelsSize: Int64?

    var body: some View {
        Group {
            Section {
                Picker("Unload when idle", selection: $idleMinutes) {
                    Text("Never").tag(0)
                    ForEach([5, 15, 30, 60], id: \.self) { Text(Duration.seconds($0 * 60).formatted(.units(allowed: [.minutes]))).tag($0) }
                }
                .onChange(of: idleMinutes) { engine.scheduleIdleStop() }
                engineRow.disabled(checking)
                AdapterSettings(model: runModel, changed: { adapterPath = $0 }).id(runModel).disabled(checking)
                Button("Compare project context…") { comparingContext = true }
                    .disabled(checking || updates.installed == nil)
                    .sheet(isPresented: $comparingContext) { ContextComparisonSheet(settings: settings) }
                Button("Open training dataset…") {
                    let panel = NSOpenPanel()
                    panel.canChooseDirectories = true
                    panel.canChooseFiles = false
                    panel.message = String(localized: "Choose a folder with train.jsonl, valid.jsonl and test.jsonl.")
                    guard panel.runModal() == .OK, let folder = panel.url else { return }
                    readingDataset = true
                    checkError = nil
                    Task {
                        defer { readingDataset = false }
                        do { trainingDataset = try await Task.detached { try ProjectDataset.open(in: folder) }.value }
                        catch { checkError = error.localizedDescription }
                    }
                }
                .disabled(readingDataset || checking)
                .sheet(item: $trainingDataset) { DatasetPreview(dataset: $0) }
                if adapterPath != nil, updates.installed != nil {
                    DisclosureGroup("Compare with the base model") {
                        TextField("Test prompt", text: $testPrompt, axis: .vertical).lineLimit(2...5)
                            .disabled(checking)
                        Button("Run both checks") { Task { await runCheck(compare: true) } }
                            .disabled(checking || testPrompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                        if let comparison {
                            sample("Base model", result: comparison.base)
                            sample("With adapter", result: comparison.adapted)
                        }
                    }
                }
                if updates.installed != nil { statusRow.disabled(checking || updates.busy) }
                if hashing { ProgressView("Verifying model files…").controlSize(.small) }
                recovery
                if updates.installed == nil {
                    if checking && !hashing { ProgressView() }
                    if let checkError { Text(verbatim: checkError).foregroundStyle(StudioColor.failure) }
                }
                if updates.installed != nil {
                    if engine.state == .running { LocalResourceReadout(engine: engine) }
                    if let check {
                        checkRow(check)
                    }
                    let results = (try? JSONDecoder().decode([Measurement].self, from: measurements)) ?? []
                    if !results.isEmpty {
                        DisclosureGroup("Recent benchmarks") {
                            ForEach(results) { result in
                                VStack(alignment: .leading) {
                                    Text(verbatim: result.model).textSelection(.enabled)
                                    if let adapter = result.adapter { Text(verbatim: adapter).foregroundStyle(.secondary) }
                                    HStack {
                                        Text(result.date, style: .time)
                                        Text(verbatim: result.context.formatted())
                                        Text("First words in \(result.first.formatted(.number.precision(.fractionLength(1)))) s")
                                        if let speed = result.speed { Text("\(Int(speed.rounded())) tokens/s") }
                                    }.monospacedDigit()
                                    if let preparation = result.preparation, let total = result.total {
                                        HStack {
                                            Text("Engine preparation")
                                            Text(Duration.seconds(preparation).formatted(.units(allowed: [.seconds], fractionalPart: .show(length: 2))))
                                            Text("Total time")
                                            Text(Duration.seconds(total).formatted(.units(allowed: [.seconds], fractionalPart: .show(length: 2))))
                                            if let bytes = result.footprint {
                                                Text(verbatim: ByteCountFormatter.string(fromByteCount: Int64(clamping: bytes), countStyle: .memory))
                                            }
                                        }.monospacedDigit()
                                    }
                                }.font(.caption)
                            }
                            Button("Clear history") { measurements = Data() }
                        }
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
                        Text("Default (32K)").tag(0)
                        ForEach(ModelResources.contexts, id: \.self) { length in
                            Text(verbatim: "\(length / 1024)K").tag(length)
                        }
                    }
                    ModelResourceView(model: runModel, adapter: adapterPath, context: $llamaContext).disabled(checking)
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
        .onChange(of: settings) { check = nil; comparison = nil }
        .onChange(of: adapterPath) { check = nil; comparison = nil }
        .onChange(of: testPrompt) { comparison = nil; profileResults = nil }
        .onChange(of: settings) { profileResults = nil }
    }

    private struct Measurement: Codable, Identifiable {
        var id = UUID()
        var date = Date()
        let model: String
        let adapter: String?
        let context: Int
        let first: Double
        let speed: Double?
        var preparation: Double?
        var total: Double?
        var footprint: UInt64?
        var validJSON: Bool?
        var callsTools: Bool?
    }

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
            ViewThatFits(in: .horizontal) {
                checkMetrics(check, layout: AnyLayout(HStackLayout(spacing: 12)))
                checkMetrics(check, layout: AnyLayout(VStackLayout(alignment: .trailing)))
            }
        }.help(Text(verbatim: check.sample))
    }

    private func checkMetrics(_ check: ModelCheck, layout: AnyLayout) -> some View {
        layout {
            Text("First words in \(check.firstTextSeconds.formatted(.number.precision(.fractionLength(1)))) s")
            if let speed = check.tokensPerSecond {
                Text("\(Int(speed.rounded())) tokens/s")
            }
            Label(check.callsTools ? "Calls tools" : "Doesn’t call tools",
                  systemImage: check.callsTools ? "checkmark.circle.fill" : "xmark.circle.fill")
                .foregroundStyle(check.callsTools ? StudioColor.success : StudioColor.failure)
            if let valid = check.validJSON {
                Label("JSON", systemImage: valid ? "checkmark.circle.fill" : "xmark.circle.fill")
                    .foregroundStyle(valid ? StudioColor.success : StudioColor.failure)
            }
        }.font(.caption).fixedSize()
    }

    private var modelsFolder: URL { LocalEngine.llamaModelsFolder }

    private var runModel: String {
        llamaModel.isEmpty ? EngineSettings.suggestedGGUF[0] : llamaModel
    }

    private var settings: EngineSettings {
        EngineSettings(model: runModel, contextLength: LocalEngineOptions.llamaContext)
    }

    private func sample(_ title: LocalizedStringKey, result: ModelCheck) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title).bold()
            checkRow(result)
            Text(verbatim: result.sample).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
        }
    }

    private func profile(callsTools: Bool = false) -> CheckedProfile {
        CheckedProfile(settings: settings, idleMinutes: idleMinutes, sampling: Sampling.stored(model: runModel),
                       build: updates.installed?.tag ?? "", callsTools: callsTools)
    }

    private func localCopy(_ item: CheckedProfile?) {
        guard !checking, !updates.busy else { return }
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = item != nil
        panel.message = item == nil
            ? String(localized: "Choose the backup folder containing profile.json.")
            : String(localized: "A new folder will contain all weights, the adapter and settings. This can take several gigabytes.")
        guard panel.runModal() == .OK, let folder = panel.url else { return }
        let bundleEngine = includeEngine
        checking = true
        hashing = true
        checkError = nil
        Task {
            defer { checking = false; hashing = false }
            do {
                if let item {
                    let archive = bundleEngine ? try await EngineArchive.download(build: item.build) : nil
                    let saved = try await item.backup(in: folder, engine: archive)
                    NSWorkspace.shared.activateFileViewerSelecting([URL(filePath: saved.settings.model).deletingLastPathComponent()])
                } else {
                    let opened = try await CheckedProfile.openBackup(in: folder)
                    archiveFolder = EngineArchive.available(in: folder) ? folder : nil
                    guard updates.installed != nil || archiveFolder != nil || LlamaInstaller.isBuildTag(opened.build) else {
                        throw EngineError(String(localized: "Install llama.cpp first. This backup contains no engine archive."))
                    }
                    candidate = opened
                }
            } catch is ProfileFiles.Failure {
                checkError = String(localized: "The backup is incomplete or its files have changed.")
            } catch { checkError = error.localizedDescription }
        }
    }

    private var recovery: some View {
        let saved = CheckedProfile.history(profiles)
        return DisclosureGroup("Checked profiles") {
            if saved.contains(where: { $0.files != nil && $0.build == updates.installed?.tag }) {
                TextField("Test prompt", text: $testPrompt, axis: .vertical).lineLimit(2...5)
                Text("Both profiles run the same prompt on the installed engine. Saved settings stay unchanged.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Button("Restore from folder…") { localCopy(nil) }
            if saved.contains(where: { $0.files != nil }) {
                Toggle("Include llama.cpp in backups", isOn: $includeEngine)
                if includeEngine {
                    Text("Downloads the official build from GitHub. Installing it later requires an online checksum check.")
                        .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
            }
            ForEach(saved.indices, id: \.self) { i in
                let item = saved[i]
                VStack(alignment: .leading, spacing: 5) {
                    Text(verbatim: item.settings.model).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                    Text(verbatim: [item.build, String(item.settings.contextLength ?? EngineSettings.llamaDefaultContext),
                                    item.settings.adapter.map { URL(filePath: $0).lastPathComponent }]
                        .compactMap { $0 }.joined(separator: " · ")).font(.caption).foregroundStyle(.secondary)
                    if let files = item.files {
                        DisclosureGroup("Verified files") {
                            ForEach(files.weights + (files.adapter.map { [$0] } ?? []), id: \.path) { file in
                                VStack(alignment: .leading, spacing: 3) {
                                    Text(verbatim: URL(filePath: file.path).lastPathComponent)
                                    Text(verbatim: "SHA-256 " + file.digest).font(.caption.monospaced())
                                }.textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                            }
                        }
                    } else {
                        Text("File versions are not pinned.").font(.caption).foregroundStyle(.secondary)
                    }
                    Text(verbatim: SamplingEditor.summary(item.sampling)).font(.caption).foregroundStyle(.secondary)
                    LabeledContent("Unload when idle") {
                        if item.idleMinutes == 0 { Text("Never") }
                        else { Text(Duration.seconds(item.idleMinutes * 60).formatted(.units(allowed: [.minutes]))) }
                    }.font(.caption)
                    if restored == item, item.matches(profile()) {
                        Label("Profile restored", systemImage: "checkmark.circle").foregroundStyle(StudioColor.success)
                    }
                    if item.files != nil, item.build == updates.installed?.tag {
                        Button("Compare with current profile") { Task { await runCheck(against: item) } }
                            .disabled(testPrompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || item.matches(profile()))
                        if let results = profileResults, results.profile == item {
                            sample("Saved profile", result: results.saved)
                            sample("Current profile", result: results.current)
                        }
                    }
                    HStack {
                        Button("Check and restore…") { archiveFolder = nil; candidate = item }
                        if item.files != nil {
                            Button("Back up with weights…") { localCopy(item) }
                        }
                    }.buttonStyle(.borderless)
                }
            }
            if !saved.isEmpty {
                Button("Clear saved profiles", role: .destructive) { profiles = Data() }
            }
        }
        .disabled(checking || updates.busy)
        .alert("Restore model settings?", isPresented: Binding(get: { candidate != nil }, set: { if !$0 { candidate = nil } }),
               presenting: candidate) { item in
            if let folder = archiveFolder, updates.installed?.tag != item.build {
                Button("Install \(item.build) and restore") { Task { await restore(item, archive: folder) } }
            } else if updates.installed?.tag != item.build, LlamaInstaller.isBuildTag(item.build) {
                Button("Download \(item.build) and restore") { Task { await restore(item, exactBuild: true) } }
            }
            if updates.installed != nil {
                Button("Check and restore") { Task { await restore(item) } }
            }
            Button("Cancel", role: .cancel) {}
        } message: { item in
            if archiveFolder == nil, updates.installed?.tag != item.build, LlamaInstaller.isBuildTag(item.build) {
                Text("Downloading the saved build from GitHub verifies its checksum and installs it for all local models before testing this profile.")
            } else if updates.installed == nil {
                Text("Verify the archived engine with GitHub and install it for all local models before testing this profile.")
            } else if archiveFolder != nil, updates.installed?.tag != item.build {
                Text("Install the archived engine after verification with GitHub, or check the model with the installed version. The engine is shared by all local models.")
            } else if item.files != nil {
                Text("Verify the local files and test the saved settings with the installed engine. The model will use its saved local path.")
            } else {
                Text("Test \(item.settings.model) with the installed engine. This may download weights. Restore the model, context, adapter, sampling and idle timeout only if the check passes.")
            }
        }
    }

    private func restore(_ item: CheckedProfile, archive: URL? = nil, exactBuild: Bool = false) async {
        guard !checking, !updates.busy else { return }
        let priorEngine = updates.installed
        var switched = false
        restored = nil
        let original = profile()
        let previous = engine.state == .running ? engine.settings : nil
        let priorSampling = Sampling.stored(model: item.settings.model)
        let priorAdapter = UserDefaults.standard.string(forKey: EngineSettings.adapterKey(item.settings.model))
        checking = true
        checkError = nil
        defer { checking = false }
        do {
            if let files = item.files {
                hashing = true
                defer { hashing = false }
                do {
                    let pinned = try await files.verifiedSettings(item.settings)
                    guard pinned == item.settings else { throw ProfileFiles.Failure.changed }
                } catch is ProfileFiles.Failure {
                    throw EngineError(String(localized: "The weights or adapter changed. Restore the original files or check the model again."))
                }
            }
            guard !updates.busy, original.matches(profile()) else {
                throw EngineError(String(localized: "Settings changed during the check. Try again."))
            }
            var expected = original
            if archive != nil || exactBuild {
                let package: EngineArchive
                if let archive {
                    package = try await EngineArchive.open(in: archive, build: item.build)
                } else {
                    package = try await EngineArchive.download(build: item.build)
                }
                try Task.checkCancellation()
                guard !updates.busy, original.matches(profile()) else {
                    throw EngineError(String(localized: "Settings changed during the check. Try again."))
                }
                await updates.install(package.release, transport: package.localTransport)
                if case .failed(let reason) = updates.state { throw EngineError(reason) }
                guard updates.installed?.tag == item.build else { throw CocoaError(.executableLoad) }
                switched = true
                expected = CheckedProfile(settings: original.settings, idleMinutes: original.idleMinutes,
                                          sampling: original.sampling, build: item.build, callsTools: false)
            }
            guard let build = updates.installed?.tag, expected.matches(profile()) else {
                throw EngineError(String(localized: "Settings changed during the check. Try again."))
            }
            _ = try await engine.endpoint(for: item.settings, reload: true)
            let backend = LocalEngineBackend(settings: item.settings, sampling: item.sampling)
            let result = try await ModelCheck.run(backend, model: item.settings.model)
            try Task.checkCancellation()
            guard item.accepts(result) else {
                throw EngineError(String(localized: "The model did not return text or failed its previous tool check. Settings were left unchanged."))
            }
            guard !updates.busy, expected.matches(profile()), priorSampling == Sampling.stored(model: item.settings.model),
                  priorAdapter == UserDefaults.standard.string(forKey: EngineSettings.adapterKey(item.settings.model)) else {
                throw EngineError(String(localized: "Settings changed during the check. Try again."))
            }
            var verified = CheckedProfile(settings: item.settings, idleMinutes: item.idleMinutes, sampling: item.sampling,
                                          build: build, callsTools: result.callsTools)
            verified.files = item.files
            let history = try verified.recording(in: profiles)
            verified.apply(modelKey: ProviderSettings.modelKey(for: .llamaCpp))
            profiles = history
            restored = verified
            engine.scheduleIdleStop()
            comparison = nil
            check = result
        } catch {
            checkError = error.localizedDescription
            if switched, updates.installed?.tag == item.build, !updates.busy, let priorEngine {
                updates.restore(priorEngine)
                if case .failed(let reason) = updates.state {
                    checkError = [checkError, reason].compactMap { $0 }.joined(separator: "\n")
                }
            }
            if let previous, switched || (previous != item.settings && engine.settings == item.settings), original.matches(profile()), !updates.busy {
                do { _ = try await engine.endpoint(for: previous) }
                catch { checkError = [checkError, error.localizedDescription].compactMap { $0 }.joined(separator: "\n") }
            }
        }
    }

    private func fingerprint(_ target: EngineSettings) async throws -> ProfileFiles? {
        hashing = true
        defer { hashing = false }
        do { return try await ProfileFiles.capture(target) }
        catch is ProfileFiles.Failure {
            throw EngineError(String(localized: "The weights or adapter changed. Restore the original files or check the model again."))
        }
    }

    private func runCheck(compare: Bool = false, against savedProfile: CheckedProfile? = nil) async {
        guard !checking, !updates.busy else { return }
        let initial = profile()
        profileResults = nil
        checking = true
        checkError = nil
        defer { checking = false }
        do {
            var target = settings
            var files = try await fingerprint(target)
            if files == nil {
                // A first run can populate the engine cache. Resolve it again before the measured requests.
                _ = try await engine.endpoint(for: target)
                files = try await fingerprint(target)
            }
            if let path = files?.weights.first?.path { target.model = path }
            guard initial.matches(profile()), !updates.busy else {
                throw EngineError(String(localized: "Settings changed during the check. Try again."))
            }
            let prompt = compare || savedProfile != nil ? testPrompt : "Describe the sea in three sentences."
            var recent = (try? JSONDecoder().decode([Measurement].self, from: measurements)) ?? []
            var other: ModelCheck?
            if let savedProfile, let manifest = savedProfile.files {
                let pinned = try await manifest.verifiedSettings(savedProfile.settings)
                guard initial.matches(profile()), savedProfile.build == initial.build, !updates.busy else {
                    throw EngineError(String(localized: "Settings changed during the check. Try again."))
                }
                other = try await measure(pinned, sampling: savedProfile.sampling, prompt: prompt, recent: &recent)
                guard initial.matches(profile()), !updates.busy else {
                    throw EngineError(String(localized: "Settings changed during the check. Try again."))
                }
            }
            var base: ModelCheck?
            if compare {
                comparison = nil
                guard target.adapter != nil else { return }
                var vanilla = target
                vanilla.adapter = nil
                base = try await measure(vanilla, sampling: initial.sampling, prompt: prompt, recent: &recent)
                guard initial.settings == settings else { return }
            }
            let result = try await measure(target, reload: files != nil, sampling: initial.sampling, prompt: prompt, recent: &recent)
            guard initial.settings == settings else { return }
            guard initial.matches(profile()), !updates.busy else {
                throw EngineError(String(localized: "Settings changed during the check. Try again."))
            }
            if savedProfile == nil && initial.accepts(result) {
                var saved = CheckedProfile(settings: target, idleMinutes: initial.idleMinutes, sampling: initial.sampling,
                                           build: initial.build, callsTools: result.callsTools)
                saved.files = files
                profiles = try saved.recording(in: profiles)
            }
            if let other, let savedProfile { profileResults = (savedProfile, other, result) }
            if let base { comparison = (base, result) }
            check = result
            measurements = try JSONEncoder().encode(Array(recent.prefix(10)))
        } catch {
            check = nil
            checkError = error.localizedDescription
        }
        await refreshModelsSize()
    }

    private func measure(_ target: EngineSettings, reload: Bool = true, sampling: Sampling, prompt: String, recent: inout [Measurement]) async throws -> ModelCheck {
        let start = ContinuousClock.now
        _ = try await engine.endpoint(for: target, reload: reload)
        let ready = ContinuousClock.now
        try Task.checkCancellation()
        let result = try await ModelCheck.run(LocalEngineBackend(settings: target, sampling: sampling), model: target.model, prompt: prompt, checkJSON: true)
        let end = ContinuousClock.now
        func seconds(_ delta: Duration) -> Double {
            Double(delta.components.seconds) + Double(delta.components.attoseconds) / 1e18
        }
        recent.insert(Measurement(model: target.model, adapter: target.adapter,
                                  context: target.contextLength ?? EngineSettings.llamaDefaultContext,
                                  first: result.firstTextSeconds, speed: result.tokensPerSecond,
                                  preparation: seconds(ready - start), total: seconds(end - start),
                                  footprint: engine.memoryFootprint, validJSON: result.validJSON, callsTools: result.callsTools), at: 0)
        return result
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
                        Text(verbatim: Self.summary(sampling)).font(.caption).foregroundStyle(.secondary).lineLimit(1)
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
    static func summary(_ sampling: Sampling) -> String {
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

private struct AdapterSettings: View {
    let model: String
    @AppStorage private var path: String?
    @State private var invalid: String?
    @State private var checkingAdapter = false

    let changed: (String?) -> Void

    init(model: String, changed: @escaping (String?) -> Void) {
        self.model = model
        self.changed = changed
        _path = AppStorage(EngineSettings.adapterKey(model))
    }

    var body: some View {
        HStack {
            Button("Choose LoRA adapter…") {
                let panel = NSOpenPanel()
                panel.allowsMultipleSelection = false
                guard panel.runModal() == .OK, let url = panel.url else { return }
                checkingAdapter = true
                Task {
                    defer { checkingAdapter = false }
                    do {
                        try await Task.detached { [model] in try GGUFAdapter.validate(url, model: model) }.value
                        var settings = EngineSettings(model: model)
                        settings.adapter = url.path(percentEncoded: false)
                        try await AdapterTraining.verifyBinding(settings)
                        invalid = nil
                        path = url.path(percentEncoded: false)
                    } catch { invalid = error.localizedDescription }
                }
            }.disabled(checkingAdapter)
            if let invalid { Text(verbatim: invalid).foregroundStyle(.red) }
            if let path {
                Text(verbatim: URL(filePath: path).lastPathComponent).help(path)
                Button("Remove") { self.path = nil; invalid = nil }.disabled(checkingAdapter)
            }
        }
        .onChange(of: path, initial: true) { changed(path) }
        .help("Applied on the next request for this model.")
    }
}

private struct LocalResourceReadout: View {
    let engine: LocalEngine
    @State private var percent: Double?

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            LabeledContent("CPU", value: percent.map { $0.formatted(.number.precision(.fractionLength(1))) + "%" } ?? "—")
            if let summary = engine.offloadSummary {
                LabeledContent("GPU") { Text(verbatim: summary).textSelection(.enabled) }
            }
            if let tokens = engine.lastContextTokens {
                let maximum = engine.settings?.contextLength ?? EngineSettings.llamaDefaultContext
                LabeledContent("Last request context", value: tokens.formatted() + " / " + maximum.formatted())
                ProgressView(value: Double(min(tokens, maximum)), total: Double(max(1, maximum)))
            }
        }
        .font(.caption.monospacedDigit())
        .task(id: engine.startedAt) {
            var previous = engine.cpuReading()
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(2)) } catch { return }
                let current = engine.cpuReading()
                percent = current?.percent(since: previous)
                previous = current
            }
        }
    }
}
