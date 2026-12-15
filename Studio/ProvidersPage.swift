import AgentClients
import AgentKit
import Providers
import StudioArt
import SwiftUI

/// Agents → Providers: every engine agents run on, in one place — the API providers with their keys and the default
/// model, the subscriptions and the coding agents that bring their own engine (Claude Code, Codex, ACP agents), and
/// what runs on this Mac. They were in Settings → Providers and in the Agents list; the user found them scattered
/// (2026-12-13). An agent's card picks from what is set up here.
struct ProvidersPage: View {
    enum Part: String, CaseIterable {
        case defaults, api, coding, mac
    }

    @AppStorage("providers.part") private var part = Part.defaults

    var body: some View {
        let shown = part
        return SectionPage(title: "Providers", subtitle: "What agents run on") {
            VStack(spacing: 0) {
                HStack(spacing: 10) {
                    // What is for every agent — the default model, the limits — on a tab of its own: it stood over the
                    // API keys, so every tab looked the same (the user, 2026-12-13).
                    Picker("Section", selection: $part) {
                        Text("Default Model").tag(Part.defaults)
                        // API keys and subscriptions on one tab: both are what a model is paid through (the user, 2026-12-14).
                        Text("Keys & Subscriptions").tag(Part.api)
                        Text("Coding Agents").tag(Part.coding)
                        Text("On This Mac").tag(Part.mac)
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .fixedSize()
                    Spacer()
                }
                .font(.callout)
                .controlSize(.small)
                .padding(.horizontal, 12)
                .frame(height: 40)
                Rectangle().fill(StudioColor.hairline).frame(height: 1)
                // The part as a value read here, and a view of its own per part: switched inside the page's closure, the
                // picker moved and the page kept showing the keys (the user, 2026-12-14).
                ProvidersPart(part: shown)
                    .id(shown)
            }
        }
        #if DEBUG
        // `-StudioProvidersPart api|coding|mac` opens that part, for screenshots.
        .onAppear { if let shown = UserDefaults.standard.string(forKey: "StudioProvidersPart").flatMap(Part.init(rawValue:)) { part = shown } }
        #endif
    }
}

/// One part of the Providers page.
private struct ProvidersPart: View {
    let part: ProvidersPage.Part

    var body: some View {
        switch part {
        case .defaults:
            APIProvidersForm(showsKeys: false)
        case .api:
            APIProvidersForm(showsKeys: true)
        case .coding:
            ScrollView {
                ExternalAgentsSection()
                .pageWidth(.reading)
                .padding(20)
            }
        case .mac:
            OnThisMacForm()
        }
    }
}

/// How agents on Claude Code keep their conversation small and their turns bounded: on Claude Code's card under
/// Coding Agents, since they are the agent's and not the subscription's (the check of 2026-12-15).
struct CompactWindowRow: View {
    @AppStorage(ProviderSettings.compactWindowKey) private var compactWindow = ProviderSettings.defaultCompactWindow
    @AppStorage(ProviderSettings.freshSessionKey) private var freshSession = ProviderSettings.defaultFreshSession
    @AppStorage(ProviderSettings.turnBudgetKey) private var turnBudget = ProviderSettings.defaultTurnBudget

    var body: some View {
        LabeledContent("Sum the conversation up at") {
            Picker("Sum the conversation up at", selection: $compactWindow) {
                Text(verbatim: "150K").tag(150_000)
                Text(verbatim: "200K").tag(200_000)
                Text(verbatim: "300K").tag(300_000)
                Text("Claude Code’s own (about 400K)").tag(0)
            }
            .labelsHidden()
            .frame(width: 220)
            .help("Every step of an agent reads its whole conversation again: summed up sooner, a long task costs far fewer tokens, and the agent keeps less of the detail.")
        }
        LabeledContent("New session for a turn after") {
            Picker("New session for a turn after", selection: $freshSession) {
                Text(verbatim: "80K").tag(80_000)
                Text(verbatim: "120K").tag(120_000)
                Text(verbatim: "200K").tag(200_000)
                Text("Never").tag(0)
            }
            .labelsHidden()
            .frame(width: 220)
            .help("When a turn finished with the conversation above this, the agent's next turn starts a new session with the task's history instead of reading the whole conversation again at every step. A stopped turn goes on in its session.")
        }
        LabeledContent("Stop a turn at") {
            Picker("Stop a turn at", selection: $turnBudget) {
                Text(verbatim: "3M").tag(3_000_000)
                Text(verbatim: "5M").tag(5_000_000)
                Text(verbatim: "10M").tag(10_000_000)
                Text(verbatim: "20M").tag(20_000_000)
                Text("No limit").tag(0)
            }
            .labelsHidden()
            .frame(width: 220)
            .help("Tokens a Claude Code turn may spend, the prompt cache's included, before it stops; “go on” continues it in the same session.")
        }
    }
}

/// What runs on this Mac — the engines AI Studio installs, local servers — and the way to Local Models,
/// where models are found and downloaded.
private struct OnThisMacForm: View {
    var body: some View {
        Form {
            Section {
                // The engines' own settings — installing, loading, sampling — are on Local Models; here only the model
                // each runs.
                ForEach([ProviderKind.localEngine, .llamaCpp], id: \.self) { kind in
                    LabeledContent(kind.title) {
                        Text(verbatim: ProviderSettings.model(for: kind)).font(.code()).lineLimit(1).truncationMode(.middle)
                    }
                }
                LabeledContent("Models, engines and downloads") {
                    Button("Local Models…") {
                        NotificationCenter.default.post(name: SidebarItem.openNotification, object: SidebarItem.models.rawValue)
                    }
                }
            } header: {
                Text("On this Mac")
            } footer: {
                Text("Open models run privately on this Mac's GPU: find one on Hugging Face, download it, and use it here or for one agent.")
            }
            Section {
                ForEach([ProviderKind.ollama, .lmStudio], id: \.self) { kind in
                    ProviderKeyRow(kind: kind) {}
                }
            } header: {
                Text("Local servers")
            } footer: {
                Text("Ollama and LM Studio, when they run on this Mac; their models are listed in the model menus.")
            }
        }
        .formStyle(.grouped)
    }
}

/// API providers: the default model, which agents without their own use, the limits every agent keeps, and each
/// provider's key, saved in its row.
private struct APIProvidersForm: View {
    /// The API keys (the Keys & Subscriptions tab), or the default model and the limits every agent keeps (Default Model).
    let showsKeys: Bool
    @AppStorage(ProviderSettings.providerKey) private var providerID = ProviderKind.openAI.rawValue
    @State private var model = ""
    /// The model its agents' subagents read on; empty takes the provider's cheaper one.
    @State private var subagentModel = ""
    /// The provider's models, from its list; nil until loaded or where it has none.
    @State private var models: [ModelChoice]?
    @State private var loadingModels = false
    @State private var modelsProblem: String?
    /// Bumped when a key is saved or removed, so the rows and the picker show it.
    @State private var keysVersion = 0

    private var provider: ProviderKind { ProviderKind(rawValue: providerID) ?? .openAI }

    var body: some View {
        Form {
            if !showsKeys {
                Section {
                    Picker("Provider", selection: $providerID) {
                        ForEach(ProviderKind.allCases) { kind in
                            Text(verbatim: kind.title + (Self.isReady(kind) ? "" : " — " + String(localized: "no key"))).tag(kind.rawValue)
                        }
                    }
                    LabeledContent("Model") {
                        HStack(spacing: 6) {
                            TextField("Model", text: $model, prompt: Text(verbatim: provider.defaultModel))
                                .labelsHidden()
                                .font(.code())
                                .multilineTextAlignment(.trailing)
                                .onSubmit(saveModel)
                            ModelMenu(models: models, loading: loadingModels, problem: modelsProblem) { model = $0 }
                        }
                    }
                    ModelOptionRows(provider: provider, model: chosenModel)
                    if !provider.isOnThisMac {
                        let id = model.isEmpty ? provider.defaultModel : model
                        ModelWindowRow(model: id, reported: chosenModel?.context ?? ProviderSettings.reportedWindow(for: provider, model: id),
                                       guess: provider == .claudeSubscription ? 200_000 : nil)
                    }
                    LabeledContent("Subagents") {
                        HStack(spacing: 6) {
                            TextField("Subagents", text: $subagentModel, prompt: Text(verbatim: provider.subagentModel ?? String(localized: "The agent's own model")))
                                .labelsHidden()
                                .font(.code())
                                .multilineTextAlignment(.trailing)
                                .onSubmit(saveSubagentModel)
                            ModelMenu(models: models, loading: loadingModels, problem: nil) { subagentModel = $0 }
                        }
                    }
                    .help("The cheaper model an agent's subagents run reading jobs on — searching, reading, gathering — as Claude Code's Explore runs on Haiku — and that sums a long conversation up. Writing jobs run on the agent's own model; the agent may choose otherwise for a job.")
                    if !Self.isReady(provider) {
                        Text("\(provider.title) has no key yet: add it below, or pick another provider.")
                            .font(.callout)
                            .foregroundStyle(StudioColor.waiting)
                    }
                } header: {
                    Text("Default model")
                } footer: {
                    Text("Chats, automations and agents set to “Default” use it; an agent can have its own on the Agents page or in a project’s team.")
                }
                ModelWindowsSection()
                Section {
                    AgentLimitRows()
                } header: {
                    Text("Every agent")
                } footer: {
                    Text("A run pauses after this many steps and goes on when asked; an answer is at most this many tokens long. An agent can have its own on the Agents page.")
                }
            } else {
                Section {
                    ForEach(ProviderKind.allCases.filter(\.needsKey)) { kind in
                        ProviderKeyRow(kind: kind) { keysVersion += 1 }
                    }
                } header: {
                    Text("Keys")
                } footer: {
                    Text("Kept in the keychain. Models on this Mac need no key.")
                }
                .id(keysVersion)
                Section {
                    ForEach(ProviderKind.allCases.filter { $0.subscription != nil }) { kind in
                        ProviderKeyRow(kind: kind) {}
                    }
                } header: {
                    Text("Subscriptions")
                } footer: {
                    Text("Claude Pro/Max and ChatGPT Plus/Pro, through Claude Code and Codex signed in on this Mac. Ultracode is on each agent’s card, under Runs on.")
                }
            }
        }
        .formStyle(.grouped)
        .onAppear(perform: load)
        .onChange(of: providerID) { load() }
        .onChange(of: model) { saveModel() }
        .onChange(of: subagentModel) { saveSubagentModel() }
        .task(id: "\(providerID) \(keysVersion)") { await loadModels() }
    }

    /// The provider's own description of the model in use, when its list has it.
    private var chosenModel: ModelChoice? {
        let id = model.isEmpty ? provider.defaultModel : model
        return models?.first { $0.id == id }
    }

    private func loadModels() async {
        models = nil
        modelsProblem = nil
        guard Self.isReady(provider) else { return }
        loadingModels = true
        defer { loadingModels = false }
        let kind = provider
        do {
            let key = kind.needsKey ? try? kind.keychain.read() : nil
            let list = try await kind.models(apiKey: key ?? nil)
            if let list {
                ProviderSettings.remember(list, of: kind)
                ProviderModels.shared.keep(list, of: kind)
            }
            guard kind == provider else { return }
            models = list
        } catch {
            guard kind == provider else { return }
            modelsProblem = error.localizedDescription
        }
    }

    /// Has a key, or needs none.
    static func isReady(_ kind: ProviderKind) -> Bool { kind.isReady }

    private func load() {
        model = UserDefaults.standard.string(forKey: ProviderSettings.modelKey(for: provider)) ?? ""
        subagentModel = UserDefaults.standard.string(forKey: ProviderSettings.subagentModelKey(for: provider)) ?? ""
    }

    private func saveSubagentModel() {
        UserDefaults.standard.set(subagentModel.trimmingCharacters(in: .whitespaces), forKey: ProviderSettings.subagentModelKey(for: provider))
    }

    private func saveModel() {
        UserDefaults.standard.set(model.trimmingCharacters(in: .whitespaces), forKey: ProviderSettings.modelKey(for: provider))
    }
}

/// The provider's models to pick from, beside the field where any model can be typed.
private struct ModelMenu: View {
    let models: [ModelChoice]?
    let loading: Bool
    let problem: String?
    let pick: (String) -> Void

    var body: some View {
        if loading {
            ProgressView().controlSize(.small)
        } else if let models, !models.isEmpty {
            Menu {
                ForEach(models) { model in
                    Button {
                        pick(model.id)
                    } label: {
                        Text(verbatim: model.name.map { "\($0) · \(model.id)" } ?? model.id)
                        if let context = model.context { Text("Context \(ModelOptionRows.tokens(context))") }
                    }
                }
            } label: {
                Image(systemName: "chevron.down")
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .help("The provider’s models; any other it has can be typed")
            .accessibilityLabel("Models")
        } else if let problem {
            Image(systemName: "exclamationmark.triangle")
                .foregroundStyle(StudioColor.waiting)
                .help(Text(verbatim: problem))
                .accessibilityLabel("The models couldn’t be listed")
        }
    }
}

/// How hard the model thinks and how much of the conversation it gets, kept per provider.
struct ModelOptionRows: View {
    let provider: ProviderKind
    let model: ModelChoice?
    @State private var effort = ""
    @State private var context = 0

    /// The model's own levels when its provider lists them, else the provider's.
    private var efforts: [String] { model?.efforts ?? provider.efforts }

    var body: some View {
        Group {
            if !efforts.isEmpty {
                Picker("Effort", selection: $effort) {
                    Text(model?.defaultEffort.map { String(localized: "Model’s default (\($0))") } ?? String(localized: "Model’s default")).tag("")
                    ForEach(efforts, id: \.self) { Text(verbatim: $0).tag($0) }
                    if !effort.isEmpty, !efforts.contains(effort) { Text(verbatim: effort).tag(effort) }
                }
            }
            if provider.offersContext {
                Picker("Context", selection: $context) {
                    let window = model.flatMap { ManualModelWindows.shared.window(for: $0.id) } ?? model?.context
                    Text(window.map { String(localized: "Model’s window (\(Self.tokens($0)))") } ?? String(localized: "Model’s window")).tag(0)
                    ForEach(provider.contexts(for: model), id: \.self) { Text(verbatim: Self.tokens($0)).tag($0) }
                    if context > 0, !provider.contexts(for: model).contains(context) { Text(verbatim: Self.tokens(context)).tag(context) }
                }
                .help(provider.subscription == nil
                      ? "Older turns are left out when the conversation grows past it, which keeps long chats within the model and their cost down"
                      : "The window the program asks its model for; older turns are left out past it")
            }
        }
        .onAppear(perform: load)
        .onChange(of: provider) { load() }
        .onChange(of: effort) { UserDefaults.standard.set(effort, forKey: ProviderSettings.effortKey(for: provider)) }
        .onChange(of: context) { UserDefaults.standard.set(context, forKey: ProviderSettings.contextKey(for: provider)) }
    }

    private func load() {
        effort = UserDefaults.standard.string(forKey: ProviderSettings.effortKey(for: provider)) ?? ""
        context = UserDefaults.standard.integer(forKey: ProviderSettings.contextKey(for: provider))
    }

    /// 200K, 1M.
    static func tokens(_ count: Int) -> String {
        count >= 1_000_000 && count % 1_000_000 == 0 ? "\(count / 1_000_000)M" : "\(count / 1_000)K"
    }
}

/// One provider: whether it has a key, and saving or removing it in place.
private struct ProviderKeyRow: View {
    let kind: ProviderKind
    let changed: () -> Void
    @State private var key = ""
    @State private var editing = false
    @State private var status: String?

    private var hasKey: Bool { kind.keychain.isSavedForView == true }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(verbatim: kind.title)
                Spacer()
                if let program = kind.subscription {
                    Text("Signed in through \(program.name)").font(.caption).foregroundStyle(.secondary)
                } else if !kind.needsKey {
                    Text("Local server, no key").font(.caption).foregroundStyle(.secondary)
                } else if hasKey && !editing {
                    Label("Key saved", systemImage: "checkmark.circle.fill").font(.caption).foregroundStyle(StudioColor.success)
                    Menu {
                        Button("Replace Key…") { editing = true }
                        Button("Remove Key", role: .destructive, action: remove)
                    } label: {
                        Image(systemName: "ellipsis")
                    }
                    .menuStyle(.borderlessButton)
                    .menuIndicator(.hidden)
                    .fixedSize()
                    .accessibilityLabel("Key options")
                } else if !editing {
                    Button("Add Key…") { editing = true }
                        .controlSize(.small)
                }
            }
            if editing {
                HStack {
                    SecureField("API key", text: $key, prompt: Text("Paste the key"))
                        .labelsHidden()
                        .onSubmit(save)
                    Button("Save", action: save).disabled(key.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    Button("Cancel") {
                        editing = false
                        key = ""
                    }
                }
            }
            if let status {
                Text(verbatim: status).font(.caption).foregroundStyle(.secondary)
            }
            if let program = kind.subscription {
                Text("Your subscription, through \(program.name) on this Mac as you signed it in; AI Studio never sees the login. It talks but doesn’t use tools: to work on a project with it, choose \(program.name) as an agent.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private func save() {
        let trimmed = key.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        do {
            try kind.keychain.save(trimmed)
            key = ""
            editing = false
            status = nil
            changed()
        } catch {
            status = error.localizedDescription
        }
    }

    private func remove() {
        do {
            try kind.keychain.delete()
            changed()
        } catch {
            status = error.localizedDescription
        }
    }
}
