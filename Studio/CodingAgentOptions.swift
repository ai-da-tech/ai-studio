import AgentClients
import AgentKit
import Environments
import SwiftUI

struct CodingAgentOptions: View {
    let agent: CLIAgent
    @State private var loading = false
    @State private var failure: String?
    @State private var loaded: ProgramOptionsCache.Snapshot?
    @State private var models: [ModelChoice] = []
    @AppStorage("AgentOption.codex.model") private var model = ""
    @AppStorage("AgentOption.codex.effort") private var effort = ""
    @AppStorage("ultracode.claude") private var ultra = false
    @AppStorage("subagentModel.claudeSubscription") private var helper = ""

    var body: some View {
        if agent == .opencode {
            OpenCodeConfigurationButton {
                ProgramOptionsCache.standard.invalidate(program: .opencode, host: LocalHost().identity)
                ProviderModels.shared.keep(ProviderKind.openCodeAgent.reportedModels() ?? [], of: .openCodeAgent)
                loaded = nil
                failure = nil
            }.disabled(loading)
        }
        Text("New sessions").font(.headline)
        if agent == .codex {
            LabeledContent("Model") {
                TextField("Program default", text: $model).textFieldStyle(.roundedBorder)
                if !models.isEmpty {
                    Menu("Model") {
                        ForEach(models) { item in
                            Button(item.name ?? item.id) { model = item.id }
                        }
                    }.fixedSize()
                }
            }
            let levels = models.first { $0.id == model }?.efforts ?? ProviderKind.chatGPTSubscription.efforts
            Picker("Effort", selection: $effort) {
                Text("Program default").tag("")
                ForEach(levels, id: \.self) { value in
                    Text(verbatim: ProgramOptionsCache.Snapshot.readable(value)).tag(value)
                }
                if !effort.isEmpty && !levels.contains(effort) { Text(verbatim: effort).tag(effort) }
            }
            .onChange(of: model) {
                if let supported = models.first(where: { $0.id == model })?.efforts, !supported.contains(effort) { effort = "" }
            }
            .task { models = await SubscriptionBackend.models(.codex) ?? [] }
        } else {
            if agent == .claude {
                Toggle("Ultracode", isOn: $ultra)
                LabeledContent("Subagent model") {
                    TextField("Program default", text: $helper).textFieldStyle(.roundedBorder)
                }
                Text("Sandbox").font(.subheadline.bold())
                ForEach(AgentSession.claudeOptions(model: nil, effort: nil)) { option in
                    ProgramSetting(agent: agent, option: option, sandbox: true)
                }
                Text("Mac & SSH").font(.subheadline.bold())
            }
            HStack {
                Button(agent == .opencode ? LocalizedStringKey("Check launch and load options") : LocalizedStringKey("Load options on this Mac")) { Task { await load() } }
                    .disabled(loading || ExternalAgents.shared.adapter(for: agent) == nil)
                if loading { ProgressView().controlSize(.small) }
            }
            AgentFailureLine(text: failure)
            if let snapshot = loaded ?? snapshotForCard {
                if agent == .opencode, loaded != nil {
                    Text("OpenCode started. Provider credentials were not tested.").foregroundStyle(.secondary)
                }
                HStack {
                    Text("Last session")
                    Text(snapshot.recorded, style: .relative)
                }.font(.caption).foregroundStyle(.secondary)
                ForEach(snapshot.options) { option in
                    if option.isMode {
                        LabeledContent(option.name) {
                            Text("Set in the conversation")
                                .help(option.choices.map(\.name).joined(separator: ", "))
                        }
                    } else if agent != .claude || option.id != "ultracode" {
                        ProgramSetting(agent: agent, option: option)
                    }
                }
            } else {
                Text("Loading starts the agent without sending a question.")
                    .font(.callout).foregroundStyle(.secondary)
            }
        }
    }
    private var snapshotForCard: ProgramOptionsCache.Snapshot? {
        if agent == .opencode {
            return ProgramOptionsCache.standard.snapshot(program: agent, host: LocalHost().identity)
        }
        return ProgramOptionsCache.standard.latest(program: agent)
    }

    private func load() async {
        guard !loading, let adapter = ExternalAgents.shared.adapter(for: agent) else { return }
        loading = true
        loaded = nil
        failure = nil
        defer { loading = false }
        do {
            let host = LocalHost()
            let session = try await ExternalAgents.shared.start(adapter, on: host, in: NSHomeDirectory()) { _ in nil }
            do {
                try await session.startSession(meta: ClaudeReadGuard.acpMeta)
            } catch {
                await session.close()
                throw error
            }
            let options = await session.configOptions
            await session.close()
            guard options.contains(where: { !$0.choices.isEmpty }) else {
                failure = String(localized: "The agent reported no selectable options.")
                return
            }
            ProviderModels.shared.record(options, program: agent, host: host.identity)
            loaded = ProgramOptionsCache.standard.snapshot(program: agent, host: host.identity)
        } catch {
            failure = error.localizedDescription
        }
    }
}

private struct ProgramSetting: View {
    let option: AgentConfigOption
    let key: String
    @AppStorage private var saved: String

    init(agent: CLIAgent, option: AgentConfigOption, sandbox: Bool = false) {
        self.option = option
        key = sandbox ? AgentSession.sandboxOptionKey(agent: agent.id, option: option.id)
            : AgentSession.optionKey(agent: agent.id, option: option.id)
        _saved = AppStorage(wrappedValue: "", key)
    }

    var body: some View {
        Picker(option.name, selection: Binding(get: { saved }, set: { value in
            if value.isEmpty { UserDefaults.standard.removeObject(forKey: key) } else { saved = value }
        })) {
            Text("Program default").tag("")
            ForEach(option.choices) { choice in
                Text(verbatim: choice.name).tag(choice.value).help(choice.description ?? choice.value)
            }
            if !saved.isEmpty && !option.choices.contains(where: { $0.value == saved }) {
                Text(verbatim: saved).tag(saved)
            }
        }
        .help(option.description ?? option.name)
    }
}
