import AgentClients
import ImageIO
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
    /// The suggestion picked with ↑ and ↓ while an @ is being typed.
    @State private var mentionPick = 0

    var body: some View {
        VStack(spacing: 0) {
            ScrollViewReader { proxy in
                ScrollView {
                  VStack(spacing: 0) {
                    // Not lazy: a lazy stack guesses the height of what it hasn't drawn, and a finished turn
                    // giving way to its kept entry left the end scrolled past the content.
                    VStack(alignment: .leading, spacing: 22) {
                        Color.clear.frame(height: 0).id("top")
                        if History.self == EmptyView.self, session.turns.isEmpty {
                            EmptyChat(agents: agents)
                        }
                        history()
                        ForEach(session.turns.filter { showsFinishedTurns || !$0.transcript.isFinished && $0.errorMessage == nil }) { turn in
                            TurnView(turn: turn, isLast: turn.id == session.turns.last?.id && !session.isRunning) {
                                session.ask(String(localized: "Continue."))
                            }
                        }
                    }
                    .pageWidth(.reading, alignment: .leading)
                    .padding(.horizontal, 24)
                    .padding(.top, 20)
                    .padding(.bottom, 10)
                    // The end right under the last line: inside the stack it took the stack's spacing too, and the
                    // answer ended well above the message field.
                    Color.clear.frame(height: 1).id("end")
                  }
                }
                // Opens at the end and stays there as the content grows, without a scroll per word; a conversation
                // shorter than the window starts at its top instead of hanging at the bottom (docs/DESIGN.md).
                .defaultScrollAnchor(.bottom, for: .initialOffset)
                .defaultScrollAnchor(.bottom, for: .sizeChanges)
                .defaultScrollAnchor(.top, for: .alignment)
                // Only the reader leaves the end: content growing under a still offset — a step, its output — left
                // the end behind by itself before, and the answer stopped being followed until scrolled by hand.
                .onScrollGeometryChange(for: ChatScroll.self) { geometry in
                    ChatScroll(offset: geometry.contentOffset.y,
                               atBottom: geometry.contentOffset.y + geometry.containerSize.height >= geometry.contentSize.height - 48,
                               pastEnd: geometry.contentSize.height > geometry.containerSize.height
                                   && geometry.contentOffset.y + geometry.containerSize.height > geometry.contentSize.height + 2)
                } action: { old, new in
                    // A finished turn giving way to its shorter kept entry left empty space under the answer: back
                    // to the end.
                    if new.pastEnd, !old.pastEnd { proxy.scrollTo("end", anchor: .bottom) }
                    if new.atBottom {
                        atEnd = true
                    } else if new.offset < old.offset - 1 {
                        atEnd = false
                    }
                }
                .onChange(of: session.turns.last?.transcript) {
                    guard atEnd else { return }
                    proxy.scrollTo("end", anchor: .bottom)
                    // Once more after the new lines are laid out: the first scroll goes to the end as it was.
                    Task { @MainActor in
                        await Task.yield()
                        if atEnd { proxy.scrollTo("end", anchor: .bottom) }
                    }
                }
                #if DEBUG
                // `-StudioConversationTop YES` shows the conversation from its start, for screenshots of its history.
                .task {
                    guard UserDefaults.standard.bool(forKey: "StudioConversationTop") else { return }
                    try? await Task.sleep(for: .seconds(2))
                    proxy.scrollTo("top", anchor: .top)
                }
                #endif
                // A new question goes to the end, wherever the reader was.
                .onChange(of: session.turns.count) {
                    atEnd = true
                    proxy.scrollTo("end", anchor: .bottom)
                }
            }
            if let approval = session.approval {
                ApprovalCard(approval: approval, agent: session.agent) { session.resolve($0) }
                    .frame(maxWidth: PageWidth.reading.rawValue)
                    .padding(.horizontal, 24)
                    .padding(.bottom, 8)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }
            composer
                .onDrop(of: [.fileURL], isTargeted: $isDropTarget, perform: drop)
                .frame(maxWidth: PageWidth.reading.rawValue)
                .padding(.horizontal, 24)
                .padding(.bottom, 16)
        }
        // A question from the agent rises over the field and goes back down when answered.
        .animation(.snappy, value: session.approval != nil)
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
                guard composerFocused, Self.isPaste(event), pasteFiles() else { return event }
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

    /// The `@…` being typed at the end of the message, without its `@`; nil when none is.
    private var mentionTyped: String? {
        guard let last = draft.split(separator: " ", omittingEmptySubsequences: false).last?
            .split(separator: "\n", omittingEmptySubsequences: false).last, last.hasPrefix("@") else { return nil }
        return String(last.dropFirst()).lowercased()
    }

    /// The chat's agents whose handle starts with what follows the `@`.
    private var mentionMatches: [AgentProfile] {
        guard let typed = mentionTyped else { return [] }
        return agents.filter { typed.isEmpty || $0.id.lowercased().hasPrefix(typed) }
    }

    /// Puts the agent's handle in place of the `@…` typed.
    private func complete(_ agent: AgentProfile) {
        guard let typed = mentionTyped else { return }
        draft = String(draft.dropLast(typed.count + 1)) + "@" + agent.id + " "
        mentionPick = 0
    }

    private func moveMentionPick(_ step: Int) -> KeyPress.Result {
        let count = mentionMatches.count
        guard count > 0 else { return .ignored }
        mentionPick = (mentionPick + step + count) % count
        return .handled
    }

    private func acceptMention() -> KeyPress.Result {
        let matches = mentionMatches
        guard !matches.isEmpty else { return .ignored }
        complete(matches[min(mentionPick, matches.count - 1)])
        return .handled
    }

    /// The agents an `@` can call, above the field while it is typed.
    @ViewBuilder private var mentionList: some View {
        let matches = mentionMatches
        if !matches.isEmpty {
            VStack(alignment: .leading, spacing: 2) {
                ForEach(Array(matches.enumerated()), id: \.element.id) { index, agent in
                    Button { complete(agent) } label: {
                        HStack(spacing: 8) {
                            AgentAvatar(agentID: agent.id, size: 20)
                            Text(verbatim: "@" + agent.id).fontWeight(.medium)
                            Text(verbatim: agent.displayName).foregroundStyle(.secondary).lineLimit(1)
                            Spacer()
                        }
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .contentShape(Rectangle())
                        .background(index == min(mentionPick, matches.count - 1) ? StudioColor.accent.opacity(0.18) : .clear,
                                    in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.top, 4)
            .transition(.opacity.combined(with: .move(edge: .bottom)))
        }
    }

    private var composer: some View {
        VStack(alignment: .leading, spacing: 8) {
            VStack(alignment: .leading, spacing: 6) {
                mentionList
                    .animation(.snappy(duration: 0.2), value: mentionMatches.map(\.id))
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
                        // An @ being typed: ↑ and ↓ go through the agents, Tab or Return puts the one picked in.
                        .onKeyPress(.upArrow) { moveMentionPick(-1) }
                        .onKeyPress(.downArrow) { moveMentionPick(1) }
                        .onKeyPress(.tab) { acceptMention() }
                        .onKeyPress(.return) { acceptMention() }
                        .onChange(of: mentionTyped) { mentionPick = 0 }
                        // ⇧Tab goes to the next mode, as in Claude Code, before the field moves the focus back.
                        .background(ShiftTabCatcher(isActive: composerFocused) { session.mode = session.mode.next })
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
                ModeMenu(session: session)
                EngineCheckNote(session: session)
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
    /// Whether ⌘V brings a picture rather than text: the clipboard holds one and the app that copied it put it
    /// before any text — a browser's or a messenger's image comes with its address or name, a text editor's
    /// selection puts its text first and a picture of it after.
    static func pastesPicture(_ pasteboard: NSPasteboard) -> Bool {
        let pictures: Set<NSPasteboard.PasteboardType> = [.png, .tiff, NSPasteboard.PasteboardType("public.jpeg"), NSPasteboard.PasteboardType("public.heic")]
        let texts: Set<NSPasteboard.PasteboardType> = [.string, .rtf, .rtfd, .html, NSPasteboard.PasteboardType("public.utf8-plain-text")]
        let types = pasteboard.types ?? []
        guard let picture = types.firstIndex(where: pictures.contains) else { return false }
        guard let text = types.firstIndex(where: texts.contains) else { return true }
        return picture < text
    }

    /// ⌘V whatever the keyboard layout: on a Russian one the key gives "м", and Caps Lock adds a flag of its own.
    /// macOS takes ⌘ shortcuts by the key's place on a Latin layout, so its code counts as well as its letter.
    static func isPaste(_ event: NSEvent) -> Bool {
        guard event.modifierFlags.intersection([.command, .shift, .option, .control]) == .command else { return false }
        return event.keyCode == 9 || event.charactersIgnoringModifiers?.lowercased() == "v"
    }

    private func pasteFiles() -> Bool {
        let pasteboard = NSPasteboard.general
        if let files = pasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL], !files.isEmpty {
            attach(files)
            return true
        }
        guard Self.pastesPicture(pasteboard), let image = NSImage(pasteboard: pasteboard), let tiff = image.tiffRepresentation,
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
                    TurnEngineLabel(engine: turn.engine, usage: turn.usage)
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
        if let plan = approval.call.arguments["plan"]?.stringValue { planCard(plan) } else { toolCard }
    }

    /// The agent leaves Plan with its plan: approving it lets it go on in Accept edits, or in Auto.
    private func planCard(_ plan: String) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Image(systemName: AgentMode.plan.symbol)
                    .foregroundStyle(AgentMode.plan.tint)
                Text("Approve @\(agent.id)’s plan?")
                    .font(.callout.weight(.semibold))
            }
            ScrollView {
                Text((try? AttributedString(markdown: plan, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace))) ?? AttributedString(plan))
                    .font(.callout)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .textSelection(.enabled)
            }
            .frame(maxHeight: 280)
            HStack(spacing: 8) {
                Button("Approve") { resolve(.once) }
                    .buttonStyle(.borderedProminent)
                    .help("The agent carries the plan out, editing files without asking; commands still ask")
                Button("Approve and Switch to Auto") { resolve(.everything) }
                    .help("The agent carries the plan out and asks only before harmful commands")
                Spacer()
                Button("Keep Planning", role: .cancel) { resolve(.deny) }
            }
            .controlSize(.small)
        }
        .padding(14)
        .background(AgentMode.plan.tint.opacity(0.08), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(AgentMode.plan.tint.opacity(0.35)))
    }

    private var toolCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Image(systemName: "hand.raised")
                    .foregroundStyle(StudioColor.waiting)
                Text("Run \(Text(verbatim: approval.spec.name).foregroundStyle(StudioColor.identifier))?")
                    .font(.callout.weight(.semibold))
            }
            if !summary.isEmpty {
                Text(verbatim: summary)
                    .font(.code(-2))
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
                    Button("Allow and Switch to Auto") { resolve(.everything) }
                        .help("Runs this, and from now on edits and ordinary commands here without asking; harmful commands still ask. The mode is under the message field (⇧Tab).")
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
    /// Where the model is set: a mark for this chat's or the project's own choice.
    var source = EngineSource.common

    var body: some View {
        HStack(spacing: 6) {
            AgentAvatar(agentID: agentID, size: 18)
            Text(verbatim: agentID == "default" ? "AI Studio" : "@\(agentID)")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.primary)
            if source == .chat || source == .project {
                Image(systemName: source == .chat ? "pin.fill" : "folder.fill")
                    .font(.caption2)
                    .foregroundStyle(StudioColor.accent)
                    .accessibilityLabel(source == .chat ? Text("Set for this chat") : Text("Set for this project"))
            }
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
        .background(.quaternary, in: Capsule())
    }
}

/// The conversation's mode, as in Claude Code — Manual, Accept edits, Plan, Auto — with the agent's effort under it.
/// ⇧Tab in the message field goes to the next mode; the menu can make the mode the role's.
struct ModeMenu: View {
    let session: AgentSession
    @State private var isOpen = false

    var body: some View {
        let mode = session.mode
        Button { isOpen.toggle() } label: {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 4) {
                    Image(systemName: mode.symbol)
                    Text(mode.title).lineLimit(1).fixedSize()
                }
                Image(systemName: mode.symbol)
            }
            .font(.caption.weight(mode == .manual ? .regular : .semibold))
            .foregroundStyle(mode.tint)
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .background(mode == .manual ? Color.clear : mode.tint.opacity(0.14), in: Capsule())
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .help(Text("\(Text(mode.title)): \(Text(mode.summary)). ⇧Tab switches the mode."))
        .accessibilityLabel(Text("Mode: \(Text(mode.title))"))
        .popover(isPresented: $isOpen, arrowEdge: .top) {
            ModePanel(session: session)
        }
    }
}

extension AgentMode {
    var tint: Color {
        switch self {
        case .manual: .secondary
        case .acceptEdits: StudioColor.accent
        case .plan: StudioColor.success
        case .auto: StudioColor.waiting
        }
    }
}

/// Catches ⇧Tab in its window while `isActive`, ahead of AppKit's text field, which would move the focus with it.
private struct ShiftTabCatcher: NSViewRepresentable {
    let isActive: Bool
    let action: @MainActor () -> Void

    final class Catcher: NSView {
        var isActive = false
        var action: @MainActor () -> Void = {}
        private var monitor: Any?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if let monitor { NSEvent.removeMonitor(monitor); self.monitor = nil }
            guard window != nil else { return }
            monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
                guard let self, self.isActive, event.window === self.window, event.keyCode == 48,
                      event.modifierFlags.intersection(.deviceIndependentFlagsMask) == .shift else { return event }
                MainActor.assumeIsolated { self.action() }
                return nil
            }
        }
    }

    func makeNSView(context: Context) -> Catcher { Catcher() }

    func updateNSView(_ view: Catcher, context: Context) {
        view.isActive = isActive
        view.action = action
    }
}

/// The mode menu's panel: the four modes, the effort as a slider, and the role's default.
private struct ModePanel: View {
    let session: AgentSession

    var body: some View {
        // Read so the default's line follows a change made here.
        let _ = AgentModes.shared.mode(for: session.agent.id)
        let current = session.mode
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .firstTextBaseline) {
                Text("Mode").font(.headline)
                Spacer()
                Text("⇧Tab to switch").font(.caption).foregroundStyle(.secondary)
            }
            VStack(spacing: 2) {
                ForEach(AgentMode.allCases) { mode in
                    Button { session.mode = mode } label: {
                        HStack(spacing: 10) {
                            Image(systemName: mode.symbol)
                                .foregroundStyle(mode == .manual ? Color.primary : mode.tint)
                                .frame(width: 20)
                            VStack(alignment: .leading, spacing: 1) {
                                Text(mode.title).fontWeight(.medium)
                                Text(mode.summary).font(.caption).foregroundStyle(.secondary)
                            }
                            Spacer(minLength: 12)
                            if mode == current { Image(systemName: "checkmark").fontWeight(.semibold).foregroundStyle(StudioColor.accent) }
                        }
                        .padding(.horizontal, 8)
                        .padding(.vertical, 6)
                        .background(mode == current ? Color.secondary.opacity(0.12) : .clear, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
            }
            let role = session.agent.id
            if current != session.defaultMode {
                Button("Make \(Text(current.title)) @\(role)’s Default") { session.makeModeDefault() }
                    .buttonStyle(.link)
                    .font(.caption)
            } else {
                Text("@\(role) starts in this mode").font(.caption).foregroundStyle(.secondary)
            }
            EffortSlider(session: session)
        }
        .padding(14)
        .frame(width: 350)
    }
}

/// How hard the agent thinks, as a slider over its levels: the provider's for AI Studio's agents and a team's, the
/// agent's own thinking levels for an external one. Its common setting until moved.
private struct EffortSlider: View {
    let session: AgentSession
    @AppStorage private var effort: String
    @AppStorage private var providerID: String

    init(session: AgentSession) {
        self.session = session
        _effort = AppStorage(wrappedValue: "", ProviderSettings.agentEffortKey(session.agent.id))
        _providerID = AppStorage(wrappedValue: "", ProviderSettings.agentProviderKey(session.agent.id))
    }

    private var member: ProjectAgent? { session.teamMember?(session.agent.id) }
    private var external: AgentConfigOption? { session.agentOptions.first { $0.category == "thought_level" } }

    /// The levels, their names, the one in use and whether it is the agent's own choice.
    private var scale: (values: [String], names: [String], current: String, own: Bool)? {
        if let external {
            return (external.choices.map(\.value), external.choices.map(\.name), external.currentValue, true)
        }
        let _ = (effort, providerID)
        let provider = session.policy(session.agent).provider
        guard !provider.efforts.isEmpty else { return nil }
        let policy = session.policy(session.agent)
        let own = policy.effort ?? ""
        let current = own.isEmpty ? ProviderSettings.effort(for: provider) ?? "" : own
        return (provider.efforts, provider.efforts.map { $0.capitalized }, current, policy.effortSource != .common)
    }

    /// Kept where the effort comes from now — this chat, the project, the agent — else as the agent's own.
    private func choose(_ level: String) {
        if let external { session.setAgentOption(external.id, to: level); return }
        let from = session.policy(session.agent).effortSource
        let at: EngineSource = from == .common ? (member != nil ? .project : .agent) : from
        var engine = session.engine(at: at)
        engine.effort = level
        session.saveEngine(engine, at: at)
    }

    var body: some View {
        if let scale {
            Divider()
            VStack(alignment: .leading, spacing: 6) {
                HStack(alignment: .firstTextBaseline) {
                    Text("Effort").font(.headline)
                    let name = scale.values.firstIndex(of: scale.current).map { scale.names[$0] }
                    Text(verbatim: name.map { "(\($0))" } ?? "").foregroundStyle(.secondary)
                    Spacer()
                    if scale.own, external == nil {
                        Button("As in Settings") { choose("") }.buttonStyle(.link).font(.caption)
                    }
                }
                let index = Binding<Double>(
                    get: { Double(scale.values.firstIndex(of: scale.current) ?? scale.values.count / 2) },
                    set: { value in
                        let level = scale.values[min(max(Int(value.rounded()), 0), scale.values.count - 1)]
                        if level != scale.current { choose(level) }
                    })
                Slider(value: index, in: 0...Double(max(scale.values.count - 1, 1)), step: 1) {
                    Text("Effort")
                } minimumValueLabel: {
                    Text(verbatim: scale.names.first ?? "").font(.caption2).foregroundStyle(.secondary)
                } maximumValueLabel: {
                    Text(verbatim: scale.names.last ?? "").font(.caption2).foregroundStyle(.secondary)
                }
                .labelsHidden()
                .disabled(session.isRunning || scale.values.count < 2)
                .help("How hard the agent's model thinks before it answers")
            }
        }
    }
}

/// What would keep the agent's engine from answering, said before the message is sent, with the way to fix it: no key
/// for its provider, its subscription's program not on this Mac, a model its provider doesn't list.
private struct EngineCheckNote: View {
    let session: AgentSession
    @Environment(\.openSettings) private var openSettings
    private var programs: SubscriptionPrograms { .shared }
    private let models = ProviderModels.shared

    var body: some View {
        let provider = session.policy(session.agent).provider
        problem
            .task(id: provider) { if let needed { programs.check(needed) } }
    }

    /// The program a role on a subscription answers through in text: Claude Code reading questions on its input or
    /// Codex's app-server, kept for the conversation. Agents and roles with tools run on this Mac through the adapters
    /// AI Studio fetches itself, so they need nothing installed.
    private var needed: CLIAgent? {
        guard ExternalAgents.shared.cliAgent(for: session.agent) == nil, ExternalAgents.shared.agent(for: session.agent) == nil,
              session.engineProgram == nil else { return nil }
        return session.policy(session.agent).provider.subscription?.agent
    }

    @ViewBuilder private var problem: some View {
        let policy = session.policy(session.agent)
        let provider = policy.provider
        // The agent's program — the agent itself, or its subscription's — not on this Mac: one button installs it.
        if session.runsOnThisMac, let needed, programs.installed[needed] == false {
            AgentProgramInstall(agent: needed, programs: programs)
        } else if ExternalAgents.shared.cliAgent(for: session.agent) != nil || ExternalAgents.shared.agent(for: session.agent) != nil {
            // External agents bring their own engine.
            EmptyView()
        } else if !provider.isReady {
            Button { SettingsPage.providers.open(with: openSettings) } label: {
                Label("No key for \(provider.title) — Settings…", systemImage: "key")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(StudioColor.failure)
            }
            .buttonStyle(.plain)
            .help("Agents on this provider can’t answer until its key is added in Settings → Providers")
        } else if isUnknown(policy.model, on: provider) {
            Button {
                // The model goes back to the provider's own from Settings, where it was chosen.
                var engine = session.engine(at: policy.source)
                engine.model = ""
                session.saveEngine(engine, at: policy.source)
            } label: {
                Label("\(policy.model) isn’t on \(provider.title)’s list — Use \(ProviderSettings.model(for: provider))", systemImage: "questionmark.diamond")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(StudioColor.waiting)
                    .lineLimit(1)
            }
            .buttonStyle(.plain)
            .help("The provider may refuse a model it doesn’t list; click to use its model from Settings")
        }
    }

    /// A model the provider's list, once read, doesn't have; the subscriptions' own default and models on this Mac
    /// aren't judged.
    private func isUnknown(_ model: String, on provider: ProviderKind) -> Bool {
        guard source(provider), model != SubscriptionBackend.defaultModel, !model.isEmpty else { return false }
        let list = models.models(of: provider)
        return !list.isEmpty && !list.contains { $0.id == model || $0.id == model.replacingOccurrences(of: "[1m]", with: "") }
    }

    private func source(_ provider: ProviderKind) -> Bool { !provider.isOnThisMac }
}

/// Whether each agent's program is on this Mac, looked up once per run; installed from here with its vendor's
/// installer.
@MainActor @Observable
final class SubscriptionPrograms {
    static let shared = SubscriptionPrograms()
    private(set) var installed: [CLIAgent: Bool] = [:]
    private(set) var installing: CLIAgent?
    private(set) var problems: [CLIAgent: String] = [:]
    private var asked: Set<CLIAgent> = []

    func check(_ agent: CLIAgent) {
        guard asked.insert(agent).inserted else { return }
        Task { installed[agent] = await agent.isInstalled() }
    }

    func check(_ program: SubscriptionBackend.Program) { check(program.agent) }

    /// Runs the installer; once the program is there, Terminal opens it to sign in.
    func install(_ agent: CLIAgent) {
        guard installing == nil else { return }
        installing = agent
        problems[agent] = nil
        Task {
            defer { installing = nil }
            do {
                try await agent.install()
                installed[agent] = await agent.isInstalled()
                if installed[agent] == true { await signIn(agent) } else { problems[agent] = String(localized: "Installed, but not found where it should be.") }
            } catch {
                problems[agent] = error.localizedDescription
            }
        }
    }

    /// The program in Terminal, where it signs in with the user's own account; AI Studio never sees it.
    func signIn(_ agent: CLIAgent) async {
        guard let path = await agent.path(), let terminal = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.Terminal") else { return }
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = true
        _ = try? await NSWorkspace.shared.open([URL(filePath: path)], withApplicationAt: terminal, configuration: configuration)
    }
}

/// Under the message field when the agent's program isn't on this Mac: install it with its vendor's installer —
/// no Node, no editor — then sign in.
private struct AgentProgramInstall: View {
    let agent: CLIAgent
    let programs: SubscriptionPrograms

    var body: some View {
        HStack(spacing: 8) {
            Label("\(agent.name) isn’t on this Mac", systemImage: "exclamationmark.triangle")
                .foregroundStyle(StudioColor.failure)
            if programs.installing == agent {
                ProgressView().controlSize(.small)
                Text("Installing…").foregroundStyle(.secondary)
            } else {
                Button("Install \(agent.name)") { programs.install(agent) }
                    .disabled(programs.installing != nil)
                    .help("Runs \(agent.name)’s own installer — the program goes to your home folder — then Terminal opens it to sign in")
            }
            if let problem = programs.problems[agent] {
                Text(verbatim: problem).foregroundStyle(StudioColor.failure).lineLimit(1).help(problem)
            }
        }
        .font(.caption.weight(.semibold))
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

    /// Where a choice made here is kept; nil follows where the agent's engine comes from now.
    @State private var savesTo: EngineSource?

    private var effectiveProvider: ProviderKind { ProviderKind(rawValue: chosenProvider) ?? inherited.provider }

    /// A project team's member: its model and effort are the team's, changed here as in Edit Project → Team.
    private var member: ProjectAgent? { session.teamMember?(session.agent.id) }
    private var policy: AgentPolicy { session.policy(session.agent) }
    private var inProject: Bool { member != nil || session.setProjectEngine != nil }

    /// The levels a choice can be kept at: this chat, the project, everywhere (not for a team's member, the project's).
    private var levels: [EngineSource] {
        [.chat] + (inProject ? [.project] : []) + (member == nil ? [.agent] : [])
    }

    /// Where choices go: the one picked, else the level the engine comes from, else the nearest everlasting one.
    private var target: EngineSource {
        if let savesTo, levels.contains(savesTo) { return savesTo }
        let source = policy.source
        if levels.contains(source) { return source }
        return member != nil ? .project : .agent
    }

    private func engine(at level: EngineSource) -> AgentEngine { session.engine(at: level) }
    private func save(_ engine: AgentEngine, at level: EngineSource) { session.saveEngine(engine, at: level) }

    /// What the agent would run on without the target level: the levels below it.
    private var inherited: AgentPolicy {
        switch target {
        case .chat: session.basePolicy(session.agent)
        case .project: member == nil ? AgentPolicy.standard(session.agent) : {
            var rules = AgentPolicy.standard(session.agent)
            rules.take(AgentEngine.resolve([(.agent, ProviderSettings.agentEngine(session.agent.id))], common: ProviderSettings.commonEngine))
            return rules
        }()
        case .agent, .common: {
            var rules = AgentPolicy.standard(session.agent)
            rules.take(AgentEngine.resolve([], common: ProviderSettings.commonEngine))
            return rules
        }()
        }
    }

    private var chosenProvider: String { engine(at: target).provider }
    private var chosenModel: String { engine(at: target).model }
    private var chosenEffort: String { engine(at: target).effort }

    private func choose(_ provider: String, _ model: String) {
        var engine = engine(at: target)
        engine.provider = provider
        engine.model = model
        save(engine, at: target)
    }

    private func chooseEffort(_ level: String) {
        var engine = engine(at: target)
        engine.effort = level
        save(engine, at: target)
    }

    /// Where a level is, in words.
    private func place(_ level: EngineSource) -> String {
        switch level {
        case .chat: String(localized: "This chat")
        case .project: session.projectName.map { String(localized: "Project \($0)") } ?? String(localized: "This project")
        case .agent: String(localized: "Everywhere for @\(session.agent.id)")
        case .common: String(localized: "Settings → Providers")
        }
    }

    /// Takes the level's choice away, so the agent runs on what is below it.
    private func reset(_ level: EngineSource) {
        save(AgentEngine(), at: level)
        if savesTo == level { savesTo = nil }
    }

    /// Built-in agents and a team's take a model from here; an external agent offers its own.
    private var choosesModel: Bool { StudioAgents.own.contains { $0.id == session.agent.id } || member != nil }

    /// An agent of its own — Claude Code, Codex, an ACP agent — whose model and effort it offers itself.
    private var isExternal: Bool {
        ExternalAgents.shared.cliAgent(for: session.agent) != nil || ExternalAgents.shared.agent(for: session.agent) != nil
    }

    /// The label's model: what the external agent says it runs on, with its thinking level, once it has started.
    private var shownModel: String {
        guard isExternal else {
            let policy = session.policy(session.agent)
            // Apple's model on this Mac is the only one there and takes no effort: its name says it all.
            if policy.provider == .onDevice { return policy.provider.title }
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

    @State private var showsPanel = false

    var body: some View {
        // Read so the label follows a change made here or in Settings.
        let _ = (providerID, modelID, effort, commonProviderID)
        Button { showsPanel.toggle() } label: {
            ComposerAgentLabel(agentID: session.agent.id, model: shownModel, canChange: agents.count > 1 || choosesModel || isExternal,
                               source: choosesModel ? policy.source : .common)
        }
        .buttonStyle(.plain)
        .fixedSize()
        .disabled(session.isRunning)
        .popover(isPresented: $showsPanel, arrowEdge: .top) {
            panel
                .frame(width: 400)
                .task { if choosesModel { models.load(ProviderKind.allCases.filter(\.isReady)) } }
        }
        #if DEBUG
        // `-StudioAgentPanel YES` opens the panel, for screenshots.
        .task { if UserDefaults.standard.bool(forKey: "StudioAgentPanel") { try? await Task.sleep(for: .seconds(2)); showsPanel = true } }
        #endif
        .help(choosesModel && policy.source != .common
              ? Text("Who answers and on which model; type @name to switch agents. The model is set for: \(place(policy.source))")
              : Text("Who answers and on which model; type @name to switch agents"))
    }

    // MARK: The panel

    /// Who answers, then on what: the model, its effort and where the choice is kept, each one control.
    private var panel: some View {
        VStack(alignment: .leading, spacing: 12) {
            if agents.count > 1 {
                VStack(alignment: .leading, spacing: 2) {
                    panelTitle("Who answers")
                    ForEach(agents) { agent in agentRow(agent) }
                }
            }
            if choosesModel {
                if agents.count > 1 { Divider() }
                Grid(alignment: .leading, horizontalSpacing: 10, verticalSpacing: 10) {
                    GridRow {
                        Text("Model").foregroundStyle(.secondary).gridColumnAlignment(.trailing)
                        modelPicker
                    }
                    if !effectiveProvider.efforts.isEmpty {
                        GridRow {
                            Text("Effort").foregroundStyle(.secondary)
                            effortPicker
                        }
                    }
                    if levels.count > 1 {
                        GridRow {
                            Text("Applies to").foregroundStyle(.secondary)
                            Picker("Applies to", selection: Binding(get: { target }, set: { savesTo = $0 })) {
                                ForEach(levels, id: \.self) { Text(shortPlace($0)).tag($0) }
                            }
                            .pickerStyle(.segmented)
                            .labelsHidden()
                            .frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }
                }
                .font(.callout)
                sourceNote
            }
            if isExternal {
                if choosesModel || agents.count > 1 { Divider() }
                externalOptions
            }
        }
        .padding(14)
    }

    private func panelTitle(_ title: LocalizedStringKey) -> some View {
        Text(title).font(.caption.weight(.semibold)).foregroundStyle(.secondary).padding(.bottom, 2)
    }

    /// An agent to answer: its avatar and handle, what it runs on, a check by the one answering now.
    private func agentRow(_ agent: AgentProfile) -> some View {
        let isCurrent = session.agent.id == agent.id
        let policy = session.policy(agent)
        // An external agent runs on what it chooses itself: its name says which it is.
        let runsOn = agent.model.hasPrefix("cli:") || agent.model.hasPrefix("acp:") ? agent.displayName
            : policy.provider == .onDevice ? policy.provider.title
            : [policy.provider.title, policy.model == SubscriptionBackend.defaultModel ? "" : policy.model].filter { !$0.isEmpty }.joined(separator: " · ")
        return Button { session.agent = agent } label: {
            HStack(spacing: 8) {
                AgentAvatar(agentID: agent.id, size: 20)
                Text(verbatim: "@\(agent.id)").font(.callout.weight(.medium))
                Text(verbatim: runsOn).font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                Spacer(minLength: 6)
                if isCurrent { Image(systemName: "checkmark").font(.caption.weight(.semibold)).foregroundStyle(.tint) }
            }
            .padding(.horizontal, 6)
            .frame(height: 26)
            .background(isCurrent ? AnyShapeStyle(.quaternary) : AnyShapeStyle(.clear), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    /// Every ready provider's models in one menu, by provider; what is below first.
    private var modelPicker: some View {
        let current = chosenProvider.isEmpty && chosenModel.isEmpty ? "" : "\(chosenProvider)|\(chosenModel)"
        let ready = ProviderKind.allCases.filter(\.isReady)
        let listed = Set([""] + ready.flatMap { kind in ["\(kind.rawValue)|"] + models.models(of: kind).map { "\(kind.rawValue)|\($0.id)" } })
        return HStack(spacing: 6) {
            Picker("Model", selection: Binding(get: { current }, set: { value in
                let parts = value.split(separator: "|", maxSplits: 1, omittingEmptySubsequences: false).map(String.init)
                choose(parts.first ?? "", parts.count > 1 ? parts[1] : "")
            })) {
                Text("\(Text(target == .agent ? "As in Settings" : "As Below")): \(inherited.provider.title) · \(inherited.model)").tag("")
                ForEach(ready) { kind in
                    Section(kind.title) {
                        Text("\(kind.title) · \(ProviderSettings.model(for: kind))").tag("\(kind.rawValue)|")
                        ForEach(models.models(of: kind)) { model in
                            Text(verbatim: "\(kind.title) · \(model.name ?? model.id)").tag("\(kind.rawValue)|\(model.id)")
                        }
                    }
                }
                if !listed.contains(current) { Text(verbatim: current.replacingOccurrences(of: "|", with: " · ")).tag(current) }
            }
            .labelsHidden()
            .frame(maxWidth: .infinity, alignment: .leading)
            Button { SettingsPage.providers.open(with: openSettings) } label: { Image(systemName: "key") }
                .buttonStyle(.borderless)
                .help("Add a key for another provider")
        }
    }

    private var effortPicker: some View {
        Picker("Effort", selection: Binding(get: { chosenEffort }, set: { chooseEffort($0) })) {
            if let below = inherited.effort ?? ProviderSettings.effort(for: effectiveProvider) {
                Text("\(Text(target == .agent ? "As in Settings" : "As Below")): \(below)").tag("")
            } else {
                Text(target == .agent ? "As in Settings" : "As Below").tag("")
            }
            Divider()
            ForEach(effectiveProvider.efforts, id: \.self) { Text(verbatim: $0).tag($0) }
            if !chosenEffort.isEmpty, !effectiveProvider.efforts.contains(chosenEffort) { Text(verbatim: chosenEffort).tag(chosenEffort) }
        }
        .labelsHidden()
        .fixedSize()
    }

    /// Where the engine comes from now, with the way back to what is below it.
    @ViewBuilder private var sourceNote: some View {
        let policy = policy
        HStack(spacing: 6) {
            Text("Now set in: \(place(policy.source))").foregroundStyle(.secondary)
            if policy.source != .common {
                Button("Reset") { reset(policy.source) }.buttonStyle(.link)
            }
        }
        .font(.caption)
        if policy.effortSource != policy.source, policy.effortSource != .common {
            HStack(spacing: 6) {
                Text("Effort set in: \(place(policy.effortSource))").foregroundStyle(.secondary)
                Button("Reset") {
                    var engine = engine(at: policy.effortSource)
                    engine.effort = ""
                    save(engine, at: policy.effortSource)
                }
                .buttonStyle(.link)
            }
            .font(.caption)
        }
    }

    /// A level in a word, for the segmented control.
    private func shortPlace(_ level: EngineSource) -> LocalizedStringKey {
        switch level {
        case .chat: "This Chat"
        case .project: "This Project"
        case .agent: "Everywhere"
        case .common: "Settings"
        }
    }

    /// What an external agent offers for its session — model, mode, thinking — each a menu, once it has started.
    @ViewBuilder private var externalOptions: some View {
        if let problem = session.optionError {
            Text(verbatim: problem).font(.caption).foregroundStyle(StudioColor.failure)
        }
        if session.agentOptions.isEmpty {
            if session.isPreparing {
                HStack(spacing: 6) {
                    ProgressView().controlSize(.small)
                    Text("Starting @\(session.agent.id)…").foregroundStyle(.secondary)
                }
                .font(.callout)
            } else {
                // The agent lists its models, modes and efforts itself, once started: here without a question.
                Button("Show Its Models and Modes", systemImage: "slider.horizontal.3") { session.prepareExternal() }
            }
        } else {
            Grid(alignment: .leading, horizontalSpacing: 10, verticalSpacing: 10) {
                ForEach(session.agentOptions) { option in
                    GridRow {
                        Text(verbatim: option.id == AgentConfigOption.modesID ? String(localized: "Mode") : option.name)
                            .foregroundStyle(.secondary).gridColumnAlignment(.trailing)
                        Picker(option.name, selection: Binding(get: { option.currentValue }, set: { session.setAgentOption(option.id, to: $0) })) {
                            ForEach(option.choices) { choice in Text(verbatim: choice.name).tag(choice.value) }
                        }
                        .labelsHidden()
                    }
                }
            }
            .font(.callout)
        }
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

/// A picture's thumbnail, or the file's icon. The picture is shrunk once, off the main thread, and kept: a
/// screenshot decoded whole on every redraw of a streaming answer stopped the window.
struct FileThumbnail: View {
    let file: URL
    var side: CGFloat = 22
    @State private var image: NSImage?

    var body: some View {
        Image(nsImage: image ?? NSWorkspace.shared.icon(forFile: file.path(percentEncoded: false)))
            .resizable()
            .aspectRatio(contentMode: image == nil ? .fit : .fill)
            .frame(width: side, height: side)
            .clipShape(RoundedRectangle(cornerRadius: 4, style: .continuous))
            .task(id: file) {
                guard MessageAttachments.isImage(file) else { return }
                let pixels = Int(side * 3)
                if let cached = Thumbnails.cache.object(forKey: "\(pixels) \(file.path)" as NSString) {
                    image = cached
                    return
                }
                let file = file
                let made = await Task.detached(priority: .userInitiated) { Thumbnails.make(file, pixels: pixels) }.value
                if let made {
                    Thumbnails.cache.setObject(made, forKey: "\(pixels) \(file.path)" as NSString)
                    image = made
                }
            }
    }
}

/// Small pictures of attached images, made with ImageIO without decoding the whole picture.
enum Thumbnails {
    nonisolated(unsafe) static let cache = NSCache<NSString, NSImage>()

    nonisolated static func make(_ file: URL, pixels: Int) -> NSImage? {
        guard let source = CGImageSourceCreateWithURL(file as CFURL, nil) else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: pixels,
        ]
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { return nil }
        return NSImage(cgImage: image, size: NSSize(width: image.width, height: image.height))
    }
}

/// What answered a turn and what it took: the engine, then the tokens read and written — tokens, never money.
/// What answered a turn and the tokens it took, in its header — a kept turn's too.
struct TurnEngineLabel: View {
    let engine: String?
    let usage: TokenUsage

    var body: some View {
        HStack(spacing: 6) {
            if let engine, !engine.isEmpty {
                Text(verbatim: engine)
            }
            if engine?.isEmpty == false, usage.input + usage.output > 0 {
                Text(verbatim: "·")
            }
            if usage.input + usage.output > 0 {
                if usage.cached > 0 {
                    // Most of a long run's reading is the cache: shown apart, as it costs about a tenth.
                    Text("\(usage.input - usage.cached, format: .number.notation(.compactName)) in + \(usage.cached, format: .number.notation(.compactName)) cached · \(usage.output, format: .number.notation(.compactName)) out")
                        .monospacedDigit()
                        .help(Text("Tokens the turn read and wrote, its teammates’ and subagents’ included: \(usage.input - usage.cached) read anew, \(usage.cached) read back from the prompt cache at about a tenth of the price, \(usage.output) written"))
                } else {
                    Text("\(usage.input, format: .number.notation(.compactName)) in · \(usage.output, format: .number.notation(.compactName)) out")
                        .monospacedDigit()
                        .help(Text("Tokens the turn read and wrote, its teammates’ and subagents’ included: \(usage.input) in, \(usage.output) out"))
                }
            }
        }
        .font(.caption)
        .foregroundStyle(.tertiary)
        .lineLimit(1)
    }
}

/// Where the conversation is scrolled: the offset, to tell the reader's scroll up from content growing, and
/// whether its end shows.
private struct ChatScroll: Equatable {
    let offset: CGFloat
    let atBottom: Bool
    /// Scrolled past the end of a conversation taller than the window: it got shorter under a still offset.
    var pastEnd = false
}
