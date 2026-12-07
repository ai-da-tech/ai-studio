import AgentKit
import Orchestration
import Store
import StudioArt
import SwiftUI

/// A conversation with agents: what came before (`history`), the turns of this session, the approval an agent
/// waits for, and the composer — type, or press Fn and speak.
struct ChatView<History: View>: View {
    let session: AgentSession
    let agents: [AgentProfile]
    /// Whether answered turns stay in view; off where `history` already shows them once kept.
    var showsFinishedTurns = true
    /// Sends what was typed; asks the session's agent when not given.
    var send: ((String) -> Void)?
    @ViewBuilder var history: () -> History
    @State private var draft = ""
    /// What was typed before dictation started; the dictated text follows it.
    @State private var draftBeforeVoice = ""
    @State private var voice = VoiceInput()
    @FocusState private var composerFocused: Bool

    var body: some View {
        VStack(spacing: 0) {
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 22) {
                        if History.self == EmptyView.self, session.turns.isEmpty {
                            EmptyChat(agents: agents)
                        }
                        history()
                        ForEach(session.turns.filter { showsFinishedTurns || !$0.transcript.isFinished && $0.errorMessage == nil }) { turn in
                            TurnView(turn: turn, isLast: turn.id == session.turns.last?.id && !session.isRunning) {
                                session.ask(String(localized: "Continue."))
                            }
                        }
                        Color.clear.frame(height: 1).id("end")
                    }
                    .frame(maxWidth: 780, alignment: .leading)
                    .frame(maxWidth: .infinity)
                    .padding(.horizontal, 24)
                    .padding(.vertical, 20)
                }
                .onChange(of: session.turns.last?.transcript) { proxy.scrollTo("end", anchor: .bottom) }
                .onChange(of: session.turns.count) { proxy.scrollTo("end", anchor: .bottom) }
            }
            if let approval = session.approval {
                ApprovalCard(approval: approval, agent: session.agent) { session.resolve($0) }
                    .frame(maxWidth: 780)
                    .padding(.horizontal, 24)
                    .padding(.bottom, 8)
            }
            composer
                .frame(maxWidth: 780)
                .padding(.horizontal, 24)
                .padding(.bottom, 16)
        }
        .onAppear {
            voice.watchFnKey()
            composerFocused = true
            #if DEBUG
            // `-StudioDictate YES` starts and stops dictation a few times by itself, to reproduce its faults.
            if UserDefaults.standard.bool(forKey: "StudioDictate") {
                Task {
                    for _ in 0..<3 {
                        try? await Task.sleep(for: .seconds(2))
                        voice.toggle()
                        try? await Task.sleep(for: .seconds(3))
                        voice.toggle()
                    }
                }
            }
            #endif
        }
        .onDisappear {
            voice.stop()
            voice.stopWatchingFnKey()
        }
        .onChange(of: voice.isListening) { _, listening in
            if listening { draftBeforeVoice = draft.isEmpty || draft.hasSuffix(" ") ? draft : draft + " " }
        }
        .onChange(of: voice.text) { _, heard in
            if voice.isListening || !heard.isEmpty { draft = draftBeforeVoice + heard }
        }
    }

    private var composer: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .bottom, spacing: 10) {
                TextField(voice.isListening ? "Listening…" : "Message \(session.agent.id == "default" ? "AI Studio" : "@" + session.agent.id)…", text: $draft, axis: .vertical)
                    .textFieldStyle(.plain)
                    .lineLimit(1...8)
                    .focused($composerFocused)
                    .onSubmit(submit)
                    .padding(.vertical, 6)
                Button {
                    voice.toggle()
                } label: {
                    Image(systemName: voice.isListening ? "mic.fill" : "mic")
                        .font(.body.weight(.medium))
                        .foregroundStyle(voice.isListening ? StudioColor.failure : .secondary)
                        .symbolEffect(.pulse, isActive: voice.isListening)
                        .frame(width: 30, height: 30)
                }
                .buttonStyle(.borderless)
                .help(voice.isListening ? "Stop dictation (Fn)" : "Dictate (Fn)")
                .accessibilityLabel(voice.isListening ? "Stop dictation" : "Dictate")
                if session.isRunning {
                    Button(action: session.stop) {
                        Image(systemName: "stop.fill")
                            .frame(width: 30, height: 30)
                    }
                    .buttonStyle(.borderless)
                    .help("Stop the agent")
                    .accessibilityLabel("Stop the agent")
                } else {
                    Button(action: submit) {
                        Image(systemName: "arrow.up")
                            .font(.body.weight(.semibold))
                            .foregroundStyle(.white)
                            .frame(width: 30, height: 30)
                            .background(draft.isEmpty ? Color.secondary.opacity(0.4) : StudioColor.accent, in: Circle())
                    }
                    .buttonStyle(.plain)
                    .disabled(draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    .keyboardShortcut(.return, modifiers: .command)
                    .help("Send (⌘↩)")
                    .accessibilityLabel("Send")
                }
            }
            .padding(.leading, 14)
            .padding(.trailing, 8)
            .padding(.vertical, 6)
            .background(.quaternary.opacity(0.35), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).strokeBorder(voice.isListening ? StudioColor.failure.opacity(0.6) : StudioColor.hairline))
            HStack(spacing: 12) {
                AgentAndModelMenu(session: session, agents: agents)
                    .id(session.agent.id)
                AllowAllToggle(session: session)
                MissingKeyNote(provider: session.policy(session.agent).provider)
                Spacer()
                if let error = voice.errorMessage {
                    Text(verbatim: error)
                        .foregroundStyle(StudioColor.waiting)
                        .lineLimit(2)
                } else {
                    // Only where there is room for it on one line; a narrow chat drops it.
                    ViewThatFits(in: .horizontal) {
                        Text("Fn — dictate · ⌘↩ — send")
                            .foregroundStyle(.tertiary)
                            .lineLimit(1)
                            .fixedSize()
                        Color.clear.frame(width: 0, height: 0)
                    }
                }
            }
            .font(.caption)
            .padding(.horizontal, 6)
        }
    }

    private func submit() {
        guard !session.isRunning, !draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        if voice.isListening { voice.stop() }
        var message = draft
        // `@dev …` gives the conversation to that agent, as picking it below does.
        if let mention = Mention.parse(draft, agents: agents.map(\.id)), let agent = agents.first(where: { $0.id == mention.agent }) {
            session.agent = agent
            guard !mention.message.isEmpty else {
                draft = ""
                return
            }
            message = mention.message
        }
        if let send { send(message) } else { session.ask(message) }
        draft = ""
        draftBeforeVoice = ""
    }
}

extension ChatView where History == EmptyView {
    init(session: AgentSession, agents: [AgentProfile]) {
        self.init(session: session, agents: agents, history: { EmptyView() })
    }
}

/// A question, then the agent's steps and answer.
private struct TurnView: View {
    let turn: AgentSession.Turn
    /// The conversation's last turn, with nothing running: a paused run can be continued from it.
    var isLast = false
    var carryOn: () -> Void = {}

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(verbatim: turn.question)
                .textSelection(.enabled)
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
                .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                .frame(maxWidth: .infinity, alignment: .trailing)
                .padding(.leading, 80)
            HStack(alignment: .top, spacing: 10) {
            AgentAvatar(agentID: turn.agentID, size: 24)
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 8) {
                    Text(verbatim: "@\(turn.agentID)")
                        .font(.callout.weight(.semibold))
                        .foregroundStyle(AgentLook.color(turn.agentID))
                    if !turn.transcript.isFinished && turn.errorMessage == nil {
                        HaloMark(isThinking: true)
                            .frame(width: 14, height: 14)
                    }
                }
                if turn.transcript.isCompacted {
                    Label("The earlier conversation was summed up to keep within the model’s context.", systemImage: "rectangle.compress.vertical")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                RunView(transcript: turn.transcript)
                if let steps = turn.transcript.pausedAfter {
                    HStack(spacing: 10) {
                        Label("Paused after \(steps) steps; the work so far is kept.", systemImage: "pause.circle")
                            .font(.callout)
                            .foregroundStyle(StudioColor.waiting)
                        if isLast {
                            Button("Continue", action: carryOn)
                                .controlSize(.small)
                        }
                    }
                }
                if turn.transcript.isRefused {
                    Text("The model declined to continue.")
                        .foregroundStyle(StudioColor.waiting)
                }
                if let error = turn.errorMessage {
                    Text(verbatim: error)
                        .font(.callout)
                        .foregroundStyle(StudioColor.failure)
                        .textSelection(.enabled)
                }
            }
            }
        }
    }
}

/// What the chat shows before the first question.
private struct EmptyChat: View {
    let agents: [AgentProfile]

    var body: some View {
        VStack(spacing: 14) {
            HaloMark()
                .frame(width: 44, height: 44)
            Text("Ask the project’s agents")
                .font(.title3.weight(.semibold))
            Text("Type below or press Fn and speak. Agents work in the project and ask before they change anything.")
                .multilineTextAlignment(.center)
                .foregroundStyle(.secondary)
                .frame(maxWidth: 420)
            HStack(spacing: 6) {
                ForEach(agents) { agent in
                    Text(verbatim: "@\(agent.id)")
                        .font(.caption)
                        .padding(.horizontal, 9)
                        .padding(.vertical, 3)
                        .background(.quaternary.opacity(0.5), in: Capsule())
                }
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.top, 80)
    }
}

/// The agent asks to run a tool: what it wants to do, and the user's three answers.
private struct ApprovalCard: View {
    let approval: AgentSession.Approval
    let agent: AgentProfile
    let resolve: (AgentSession.Choice) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Image(systemName: "hand.raised")
                    .foregroundStyle(StudioColor.waiting)
                Text("Run \(Text(verbatim: approval.spec.name).foregroundStyle(StudioColor.identifier))?")
                    .font(.callout.weight(.semibold))
            }
            if !summary.isEmpty {
                Text(verbatim: summary)
                    .font(.caption.monospaced())
                    .foregroundStyle(.secondary)
                    .lineLimit(4)
                    .textSelection(.enabled)
            }
            HStack(spacing: 8) {
                Button("Allow once") { resolve(.once) }
                    .buttonStyle(.borderedProminent)
                if !approval.spec.alwaysAsks {
                    Button("Allow for @\(agent.id)") { resolve(.forAgent) }
                }
                if !approval.spec.name.hasPrefix("ask_agent.@") {
                    Button("Allow Everything") { resolve(.everything) }
                        .help("Agents here stop asking and run every tool, the shell included; turn it off below the message field")
                }
                Spacer()
                Button("Deny", role: .cancel) { resolve(.deny) }
            }
            .controlSize(.small)
        }
        .padding(14)
        .background(StudioColor.waiting.opacity(0.1), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(StudioColor.waiting.opacity(0.35)))
    }

    /// The call's arguments as the user should see them: a command or path alone, otherwise the JSON.
    private var summary: String {
        let arguments = approval.call.arguments
        for key in ["command", "target", "path", "text"] {
            if let value = arguments[key]?.stringValue { return value }
        }
        if case .object(let fields) = arguments, fields.isEmpty { return "" }
        return String(decoding: arguments.json(), as: UTF8.self)
    }
}

/// Who answers in the composer: the agent's avatar and handle, and the model it runs on.
private struct ComposerAgentLabel: View {
    let agentID: String
    let model: String
    let canChange: Bool

    var body: some View {
        HStack(spacing: 6) {
            AgentAvatar(agentID: agentID, size: 18)
            Text(verbatim: agentID == "default" ? "AI Studio" : "@\(agentID)")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.primary)
            if !model.isEmpty {
                Text(verbatim: model)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            if canChange {
                Image(systemName: "chevron.up.chevron.down")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.tertiary)
            }
        }
        .padding(.leading, 3)
        .padding(.trailing, 9)
        .padding(.vertical, 3)
        .background(AgentLook.color(agentID).opacity(0.14), in: Capsule())
    }
}

/// Whether agents here ask before acting, or everything is allowed; a click switches it.
private struct AllowAllToggle: View {
    let session: AgentSession
    private var allowAll: AllowAll { .shared }

    var body: some View {
        let isOn = allowAll.isOn(session.scope)
        Button {
            allowAll.set(!isOn, for: session.scope)
            // Turned on while the agent waits: what it asked for is allowed too, unless it costs money.
            if !isOn, let approval = session.approval, !approval.spec.name.hasPrefix("ask_agent.@") { session.resolve(.once) }
        } label: {
            // The words where they fit on one line, the shield alone where they don't.
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 4) {
                    Image(systemName: isOn ? "exclamationmark.shield.fill" : "checkmark.shield")
                    Text(isOn ? "Everything allowed" : "Asks before acting").lineLimit(1).fixedSize()
                }
                Image(systemName: isOn ? "exclamationmark.shield.fill" : "checkmark.shield")
            }
            .font(.caption.weight(isOn ? .semibold : .regular))
            .foregroundStyle(isOn ? StudioColor.waiting : .secondary)
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .background(isOn ? StudioColor.waiting.opacity(0.14) : .clear, in: Capsule())
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .help(isOn ? "Agents run every tool without asking, the shell included. Click to make them ask again." : "Agents ask before changing files or running commands. Click to allow everything here.")
    }
}

/// The agent's provider has no key: said before the message is sent, with the way to Settings.
private struct MissingKeyNote: View {
    let provider: ProviderKind
    @Environment(\.openSettings) private var openSettings

    var body: some View {
        if !provider.isReady {
            Button { SettingsPage.providers.open(with: openSettings) } label: {
                Label("No key for \(provider.title) — Settings…", systemImage: "key")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(StudioColor.failure)
            }
            .buttonStyle(.plain)
            .help("Agents on this provider can’t answer until its key is added in Settings → Providers")
        }
    }
}

/// Who answers and on which model, under the message field: the agents, and every provider with a key, each
/// with its model. A model picked here becomes the agent's own; a project team's agents keep their team's.
private struct AgentAndModelMenu: View {
    let session: AgentSession
    let agents: [AgentProfile]
    @AppStorage private var providerID: String
    @AppStorage private var modelID: String
    @AppStorage private var effort: String
    @AppStorage(ProviderSettings.providerKey) private var commonProviderID = ProviderKind.openAI.rawValue
    @Environment(\.openSettings) private var openSettings

    init(session: AgentSession, agents: [AgentProfile]) {
        self.session = session
        self.agents = agents
        _providerID = AppStorage(wrappedValue: "", ProviderSettings.agentProviderKey(session.agent.id))
        _modelID = AppStorage(wrappedValue: "", ProviderSettings.agentModelKey(session.agent.id))
        _effort = AppStorage(wrappedValue: "", ProviderSettings.agentEffortKey(session.agent.id))
    }

    private var effectiveProvider: ProviderKind { ProviderKind(rawValue: providerID) ?? ProviderSettings.provider }

    /// Built-in agents take a model from here; a team's are set in the team.
    private var choosesModel: Bool { AgentProfile.builtIn.contains { $0.id == session.agent.id } }

    var body: some View {
        // Read so the label follows a change made here or in Settings.
        let _ = (providerID, modelID, effort, commonProviderID)
        Menu {
            if agents.count > 1 {
                Section("Who answers") {
                    ForEach(agents) { agent in
                        Toggle(isOn: Binding(get: { session.agent.id == agent.id }, set: { if $0 { session.agent = agent } })) {
                            Text(verbatim: "@\(agent.id)")
                            Text(verbatim: session.policy(agent).model)
                        }
                    }
                }
            }
            if choosesModel {
                Section("Model") {
                    Toggle(isOn: Binding(get: { providerID.isEmpty }, set: { if $0 { providerID = ""; modelID = "" } })) {
                        Text("As in Settings")
                        Text(verbatim: "\(ProviderSettings.provider.title) · \(ProviderSettings.model(for: ProviderSettings.provider))")
                    }
                    ForEach(ProviderKind.allCases.filter(\.isReady)) { kind in
                        Toggle(isOn: Binding(get: { providerID == kind.rawValue }, set: { if $0 { providerID = kind.rawValue; modelID = "" } })) {
                            Text(verbatim: kind.title)
                            Text(verbatim: ProviderSettings.model(for: kind))
                        }
                    }
                    Button("Add a Key…", systemImage: "key") { SettingsPage.providers.open(with: openSettings) }
                }
                if !effectiveProvider.efforts.isEmpty {
                    Section("Effort") {
                        Toggle(isOn: Binding(get: { effort.isEmpty }, set: { if $0 { effort = "" } })) {
                            Text("As in Settings")
                            if let common = ProviderSettings.effort(for: effectiveProvider) { Text(verbatim: common) }
                        }
                        ForEach(effectiveProvider.efforts, id: \.self) { level in
                            Toggle(level, isOn: Binding(get: { effort == level }, set: { if $0 { effort = level } }))
                        }
                    }
                }
            }
        } label: {
            ComposerAgentLabel(agentID: session.agent.id, model: session.policy(session.agent).model, canChange: agents.count > 1 || choosesModel)
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .fixedSize()
        .disabled(session.isRunning)
        .help("Who answers and on which model; type @name to switch agents")
    }
}
