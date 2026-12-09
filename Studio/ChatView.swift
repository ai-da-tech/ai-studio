import AgentClients
import AgentKit
import Orchestration
import Store
import StudioArt
import SwiftUI
import UniformTypeIdentifiers

/// A conversation with agents: what came before (`history`), the turns of this session, the approval an agent
/// waits for, and the composer — type, or press Fn and speak.
struct ChatView<History: View>: View {
    let session: AgentSession
    let agents: [AgentProfile]
    /// Whether answered turns stay in view; off where `history` already shows them once kept.
    var showsFinishedTurns = true
    /// Sends what was typed; asks the session's agent when not given.
    var send: ((String, [URL]) -> Void)?
    @ViewBuilder var history: () -> History
    @State private var draft = ""
    /// Files to go with the next message: chosen, dropped on the chat or pasted.
    @State private var attachments: [URL] = []
    @State private var choosesFiles = false
    @State private var isDropTarget = false
    /// Takes ⌘V in the composer when the clipboard holds files or a picture, which a text field won't paste.
    @State private var pasteMonitor: Any?
    /// What was typed before dictation started; the dictated text follows it.
    @State private var draftBeforeVoice = ""
    @State private var voice = VoiceInput()
    @FocusState private var composerFocused: Bool
    /// Whether the conversation is scrolled to its end: an answer coming in is followed only then, so reading
    /// further up isn't pulled down by it.
    @State private var atEnd = true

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
                // Opens at the end and stays there as the content grows, without a scroll per word.
                .defaultScrollAnchor(.bottom)
                .onScrollGeometryChange(for: Bool.self) { geometry in
                    geometry.contentOffset.y + geometry.containerSize.height >= geometry.contentSize.height - 48
                } action: { _, isAtEnd in
                    atEnd = isAtEnd
                }
                .onChange(of: session.turns.last?.transcript) {
                    if atEnd { proxy.scrollTo("end", anchor: .bottom) }
                }
                // A new question goes to the end, wherever the reader was.
                .onChange(of: session.turns.count) {
                    atEnd = true
                    proxy.scrollTo("end", anchor: .bottom)
                }
            }
            if let approval = session.approval {
                ApprovalCard(approval: approval, agent: session.agent) { session.resolve($0) }
                    .frame(maxWidth: 780)
                    .padding(.horizontal, 24)
                    .padding(.bottom, 8)
            }
            composer
                .onDrop(of: [.fileURL], isTargeted: $isDropTarget, perform: drop)
                .frame(maxWidth: 780)
                .padding(.horizontal, 24)
                .padding(.bottom, 16)
        }
        .onAppear {
            voice.watchFnKey()
            // The message field takes the keys unless a list has them: going through the sidebar's tasks with the
            // arrow keys opens each one, and the next arrow still moves in the list.
            if !((NSApp.keyWindow ?? NSApp.orderedWindows.first)?.firstResponder is NSTableView) { composerFocused = true }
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
        .onAppear {
            #if DEBUG
            // `-StudioAttach <path,path>` puts files in the composer, for screenshots.
            if let paths = UserDefaults.standard.string(forKey: "StudioAttach") {
                attach(paths.split(separator: ",").map { URL(filePath: String($0)) })
            }
            #endif
            pasteMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
                guard composerFocused, event.modifierFlags.intersection(.deviceIndependentFlagsMask) == .command,
                      event.charactersIgnoringModifiers == "v", pasteFiles() else { return event }
                return nil
            }
        }
        .onDisappear {
            if let pasteMonitor { NSEvent.removeMonitor(pasteMonitor) }
            pasteMonitor = nil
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
            VStack(alignment: .leading, spacing: 6) {
                if !attachments.isEmpty {
                    ScrollView(.horizontal) {
                        HStack(spacing: 6) {
                            ForEach(attachments, id: \.self) { file in
                                AttachmentChip(file: file) { attachments.removeAll { $0 == file } }
                            }
                        }
                        .padding(.top, 6)
                    }
                    .scrollIndicators(.never)
                }
                HStack(alignment: .bottom, spacing: 10) {
                    Button {
                        choosesFiles = true
                    } label: {
                        Image(systemName: "paperclip")
                            .font(.body.weight(.medium))
                            .foregroundStyle(.secondary)
                            .frame(width: 24, height: 30)
                    }
                    .buttonStyle(.borderless)
                    .help("Attach files — or drop them on the chat, or paste a picture")
                    .accessibilityLabel("Attach files")
                    .fileImporter(isPresented: $choosesFiles, allowedContentTypes: [.item], allowsMultipleSelection: true) { result in
                        if case .success(let files) = result { attach(files) }
                    }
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
                                .background(canSend ? StudioColor.accent : Color.secondary.opacity(0.4), in: Circle())
                        }
                        .buttonStyle(.plain)
                        .disabled(!canSend)
                        .keyboardShortcut(.return, modifiers: .command)
                        .help("Send (⌘↩)")
                        .accessibilityLabel("Send")
                    }
                }
            }
            .padding(.leading, 8)
            .padding(.trailing, 8)
            .padding(.vertical, 6)
            .background(.quaternary.opacity(0.35), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(isDropTarget ? StudioColor.accent : voice.isListening ? StudioColor.failure.opacity(0.6) : StudioColor.hairline,
                              lineWidth: isDropTarget ? 2 : 1))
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

    private var canSend: Bool {
        !draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !attachments.isEmpty
    }

    private func attach(_ files: [URL]) {
        for file in files where file.isFileURL && !attachments.contains(file) { attachments.append(file) }
    }

    /// Files dropped on the chat.
    private func drop(_ providers: [NSItemProvider]) -> Bool {
        for provider in providers {
            _ = provider.loadObject(ofClass: URL.self) { url, _ in
                guard let url else { return }
                Task { @MainActor in attach([url]) }
            }
        }
        return true
    }

    /// Files copied in Finder, or a picture copied from anywhere — kept as a PNG of its own until sent; false
    /// when the clipboard holds neither, so the text field pastes its text.
    private func pasteFiles() -> Bool {
        let pasteboard = NSPasteboard.general
        if let files = pasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL], !files.isEmpty {
            attach(files)
            return true
        }
        guard pasteboard.availableType(from: [.png, .tiff]) != nil, pasteboard.string(forType: .string) == nil,
              let image = NSImage(pasteboard: pasteboard), let tiff = image.tiffRepresentation,
              let png = NSBitmapImageRep(data: tiff)?.representation(using: .png, properties: [:]) else { return false }
        let file = FileManager.default.temporaryDirectory.appending(path: "Pasted \(UUID().uuidString.prefix(8)).png")
        guard (try? png.write(to: file)) != nil else { return false }
        attach([file])
        return true
    }

    private func submit() {
        guard !session.isRunning, canSend else { return }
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
        if let send { send(message, attachments) } else { session.ask(message, files: attachments) }
        attachments = []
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
            if !turn.files.isEmpty {
                HStack(spacing: 8) {
                    ForEach(turn.files, id: \.self) { file in
                        Button { NSWorkspace.shared.open(file) } label: {
                            VStack(spacing: 4) {
                                FileThumbnail(file: file, side: 64)
                                Text(verbatim: file.lastPathComponent).font(.caption2).lineLimit(1).truncationMode(.middle).frame(maxWidth: 80)
                            }
                        }
                        .buttonStyle(.plain)
                        .help(file.lastPathComponent)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .trailing)
                .padding(.leading, 80)
            }
            if !turn.question.isEmpty {
                Text(verbatim: turn.question)
                    .textSelection(.enabled)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 10)
                    .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                    .frame(maxWidth: .infinity, alignment: .trailing)
                    .padding(.leading, 80)
            }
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
    private let models = ProviderModels.shared

    init(session: AgentSession, agents: [AgentProfile]) {
        self.session = session
        self.agents = agents
        _providerID = AppStorage(wrappedValue: "", ProviderSettings.agentProviderKey(session.agent.id))
        _modelID = AppStorage(wrappedValue: "", ProviderSettings.agentModelKey(session.agent.id))
        _effort = AppStorage(wrappedValue: "", ProviderSettings.agentEffortKey(session.agent.id))
    }

    private var effectiveProvider: ProviderKind { ProviderKind(rawValue: chosenProvider) ?? ProviderSettings.provider }

    /// A project team's member: its model and effort are the team's, changed here as in Edit Project → Team.
    private var member: ProjectAgent? { session.teamMember?(session.agent.id) }
    private var chosenProvider: String { member?.provider ?? providerID }
    private var chosenModel: String { member?.model ?? modelID }
    private var chosenEffort: String { member.map { $0.effort ?? "" } ?? effort }

    private func choose(_ provider: String, _ model: String) {
        if var member {
            member.provider = provider
            member.model = model
            session.setTeamMember?(member)
        } else {
            providerID = provider
            modelID = model
        }
    }

    private func chooseEffort(_ level: String) {
        if var member {
            member.effort = level.isEmpty ? nil : level
            session.setTeamMember?(member)
        } else {
            effort = level
        }
    }

    /// Built-in agents and a team's take a model from here; an external agent offers its own.
    private var choosesModel: Bool { AgentProfile.builtIn.contains { $0.id == session.agent.id } || member != nil }

    /// An agent of its own — Claude Code, Codex, an ACP agent — whose model and effort it offers itself.
    private var isExternal: Bool {
        ExternalAgents.shared.cliAgent(for: session.agent) != nil || ExternalAgents.shared.agent(for: session.agent) != nil
    }

    /// The label's model: what the external agent says it runs on, with its thinking level, once it has started.
    private var shownModel: String {
        guard isExternal else {
            let policy = session.policy(session.agent)
            // A subscription's "default" is its program's own choice: said so, with which program.
            var model = policy.model
            if model == SubscriptionBackend.defaultModel, let program = policy.provider.subscription {
                model = program == .claude ? String(localized: "Claude Code’s default") : String(localized: "Codex’s default")
            }
            // The effort beside it, its own or Settings'.
            let effort = policy.effort ?? ProviderSettings.effort(for: policy.provider)
            return [model, effort].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · ")
        }
        let options = session.agentOptions
        let model = options.first { $0.category == "model" }?.currentName
        // Claude Code's own default effort goes unsaid; its default model is named so.
        let thinking = options.first { $0.category == "thought_level" && $0.currentValue != ClaudeCodeSession.defaultChoice }?.currentName
        return [model, thinking].compactMap { $0 }.joined(separator: " · ")
    }

    var body: some View {
        // Read so the label follows a change made here or in Settings.
        let _ = (providerID, modelID, effort, commonProviderID)
        Menu {
            if agents.count > 1 {
                Section("Who answers") {
                    ForEach(agents) { agent in
                        Toggle(isOn: Binding(get: { session.agent.id == agent.id }, set: { if $0 { session.agent = agent } })) {
                            Text(verbatim: "@\(agent.id)")
                            // An external agent runs on what it chooses itself: its name says which it is.
                            Text(verbatim: agent.model.hasPrefix("cli:") || agent.model.hasPrefix("acp:") ? agent.displayName : session.policy(agent).model)
                        }
                    }
                }
            }
            if choosesModel {
                Section("Model") {
                    Toggle(isOn: Binding(get: { chosenProvider.isEmpty }, set: { if $0 { choose("", "") } })) {
                        Text("As in Settings")
                        Text(verbatim: "\(ProviderSettings.provider.title) · \(ProviderSettings.model(for: ProviderSettings.provider))")
                    }
                    ForEach(ProviderKind.allCases.filter(\.isReady)) { kind in
                        let list = models.models(of: kind)
                        let current = chosenProvider == kind.rawValue
                        if list.isEmpty {
                            Toggle(isOn: Binding(get: { current }, set: { if $0 { choose(kind.rawValue, "") } })) {
                                Text(verbatim: kind.title)
                                Text(verbatim: ProviderSettings.model(for: kind))
                            }
                        } else {
                            // The provider's own models, as its list gives them; its model from Settings first.
                            Menu {
                                Toggle(isOn: Binding(get: { current && chosenModel.isEmpty }, set: { if $0 { choose(kind.rawValue, "") } })) {
                                    Text("As in Settings")
                                    Text(verbatim: ProviderSettings.model(for: kind))
                                }
                                Divider()
                                ForEach(list) { model in
                                    Toggle(isOn: Binding(get: { current && chosenModel == model.id }, set: { if $0 { choose(kind.rawValue, model.id) } })) {
                                        Text(verbatim: model.name ?? model.id)
                                        if model.name != nil, model.name != model.id { Text(verbatim: model.id) }
                                    }
                                }
                            } label: {
                                if current {
                                    Label(kind.title + " · " + (chosenModel.isEmpty ? ProviderSettings.model(for: kind) : chosenModel), systemImage: "checkmark")
                                } else {
                                    Text(verbatim: kind.title)
                                }
                            }
                        }
                    }
                    Button("Add a Key…", systemImage: "key") { SettingsPage.providers.open(with: openSettings) }
                }
                if !effectiveProvider.efforts.isEmpty {
                    Section("Effort") {
                        Toggle(isOn: Binding(get: { chosenEffort.isEmpty }, set: { if $0 { chooseEffort("") } })) {
                            Text("As in Settings")
                            if let common = ProviderSettings.effort(for: effectiveProvider) { Text(verbatim: common) }
                        }
                        ForEach(effectiveProvider.efforts, id: \.self) { level in
                            Toggle(level, isOn: Binding(get: { chosenEffort == level }, set: { if $0 { chooseEffort(level) } }))
                        }
                    }
                }
            }
            if isExternal {
                // What the agent itself offers for its session, in its order: model, mode, thinking…
                if let problem = session.optionError {
                    Text(verbatim: problem)
                }
                if session.agentOptions.isEmpty {
                    if session.isPreparing {
                        Text("Starting @\(session.agent.id)…")
                    } else {
                        // The agent lists its models, modes and efforts itself, once started: here without a question.
                        Button("Show Its Models and Modes", systemImage: "slider.horizontal.3") { session.prepareExternal() }
                    }
                }
                ForEach(session.agentOptions) { option in
                    Section(option.id == AgentConfigOption.modesID ? String(localized: "Mode") : option.name) {
                        ForEach(option.choices) { choice in
                            Toggle(isOn: Binding(get: { option.currentValue == choice.value },
                                                 set: { if $0 { session.setAgentOption(option.id, to: choice.value) } })) {
                                Text(verbatim: choice.name)
                                if let description = choice.description { Text(verbatim: description) }
                            }
                        }
                    }
                }
            }
        } label: {
            ComposerAgentLabel(agentID: session.agent.id, model: shownModel, canChange: agents.count > 1 || choosesModel || isExternal)
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .fixedSize()
        .disabled(session.isRunning)
        .task { if choosesModel { models.load(ProviderKind.allCases.filter(\.isReady)) } }
        .help("Who answers and on which model; type @name to switch agents")
    }
}

/// A file going with the next message: its thumbnail or icon and name, and a button to take it off.
private struct AttachmentChip: View {
    let file: URL
    let remove: () -> Void

    var body: some View {
        HStack(spacing: 6) {
            FileThumbnail(file: file, side: 22)
            Text(verbatim: file.lastPathComponent).lineLimit(1).truncationMode(.middle).frame(maxWidth: 180, alignment: .leading)
            Button(action: remove) { Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary) }
                .buttonStyle(.borderless)
                .help("Remove")
        }
        .font(.caption)
        .padding(.leading, 4)
        .padding(.trailing, 6)
        .padding(.vertical, 3)
        .background(.quaternary.opacity(0.6), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
    }
}

/// A picture's thumbnail, or the file's icon.
struct FileThumbnail: View {
    let file: URL
    var side: CGFloat = 22

    var body: some View {
        let image = MessageAttachments.isImage(file) ? NSImage(contentsOf: file) : nil
        Image(nsImage: image ?? NSWorkspace.shared.icon(forFile: file.path(percentEncoded: false)))
            .resizable()
            .aspectRatio(contentMode: image == nil ? .fit : .fill)
            .frame(width: side, height: side)
            .clipShape(RoundedRectangle(cornerRadius: 4, style: .continuous))
    }
}
