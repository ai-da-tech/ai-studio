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
    /// What the user writes while the agent works, started as a subtask with an agent of its own instead.
    var startSubtask: ((String, [URL]) -> Bool)?
    /// A task's subtasks, for the agents' line over the message field.
    var subtasks: [AgentMapTask] = []
    var openTask: ((UUID) -> Void)?
    /// What the slash commands need from the page: a new conversation, the spend.
    var commands = ChatCommandContext()
    /// The web page beside the conversation, where links to the project's servers open and elements are picked.
    var preview: PreviewModel?
    /// What came after a turn of this session, drawn under it: a task's comments from its tracker that arrived
    /// while the conversation went on (the user, 2026-12-16: a new comment from Jira at the bottom, with its text).
    var afterTurn: ((Date, Date?) -> AnyView?)?
    // Build the saved timeline in the parent. A scroll phase change must not filter
    // every saved answer against the live session again.
    @ViewBuilder var history: History
    /// Whether the conversation is scrolled to its end: an answer coming in is followed only then, so reading
    /// further up isn't pulled down by it.
    #if DEBUG
    @State private var streamMeter: FrameMeter?
    #endif
    @State private var editingMessage: TaskQueue.Message?
    @State private var atEnd = true
    @State private var chatID = UUID()
    @State private var scrollingByHand = false
    @State private var followsEnd = true
    @State private var position = ScrollPosition()
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        if let preview {
            PreviewSplit(preview: preview, session: session) { conversation }
        } else {
            conversation
        }
    }

    private static func nearEnd(_ geometry: ScrollGeometry) -> Bool {
        geometry.visibleRect.maxY >= geometry.contentSize.height - 16
    }

    private func returnToEnd(_ proxy: ScrollViewProxy) {
        session.readingOffset = nil
        scrollingByHand = false
        atEnd = true
        withAnimation(reduceMotion ? nil : .smooth(duration: 0.22)) {
            proxy.scrollTo("end", anchor: .bottom)
        }
    }

    private var conversation: some View {
        VStack(spacing: 0) {
            ScrollViewReader { proxy in
                ScrollView {
                  VStack(spacing: 0) {
                    // Not lazy: a lazy stack guesses the height of what it hasn't drawn, and a finished turn
                    // giving way to its kept entry left the end scrolled past the content.
                    VStack(alignment: .leading, spacing: 22) {
                        Color.clear.frame(height: 0).id("top")
                        if History.self == EmptyView.self, session.turnCount == 0 {
                            EmptyChat()
                        }
                        history
                        SessionTurns(session: session, showsFinished: showsFinishedTurns, afterTurn: afterTurn)
                            .environment(\.followsChatEnd, $followsEnd)
                            .id(ObjectIdentifier(session))
                        // What was written while it worked and can't be given to it before the turn ends: in the
                        // conversation at once, queued, and still to be taken back.
                        if !session.isRunning, let turn = session.turns.last, turn.errorMessage != nil, !turn.question.isEmpty {
                            Button("Prepare continuation", systemImage: "arrow.uturn.forward") {
                                let prompt = String(localized: "Check what already succeeded. Continue from the last verified step without repeating completed actions.")
                                let request = [prompt, turn.question].joined(separator: "\n\n")
                                if !session.draft.contains(request) {
                                    session.draft = [session.draft, request].filter { !$0.isEmpty }.joined(separator: "\n\n")
                                }
                                for file in turn.files where !session.draftFiles.contains(file) { session.draftFiles.append(file) }
                            }
                            .buttonStyle(.link)
                        }
                        if session.queueCount > 0 {
                            HStack {
                                Button(session.queuePaused ? "Resume queue" : "Pause queue") {
                                    session.toggleQueuePause()
                                }.buttonStyle(.glass)
                            }
                        }
                        if !session.reports.isEmpty {
                            DisclosureGroup("Pending subtask reports") {
                                ForEach(session.reports, id: \.child) { report in
                                    Text(verbatim: report.text).textSelection(.enabled).font(.callout)
                                }
                            }
                        }
                        ForEach(session.queued) { message in
                            SentWhileWorking(text: message.text.isEmpty ? message.files.map(\.lastPathComponent).joined(separator: ", ") : message.text,
                                             caption: message.isPriority ? String(localized: "High priority") : String(localized: "After this turn"),
                                             symbol: message.isPriority ? "flag.fill" : "clock") {
                                session.queued.removeAll { $0.id == message.id }
                            }
                            .contextMenu {
                                Button {
                                    TaskQueue.setPriority(!message.isPriority, for: message.id, in: &session.queued)
                                } label: {
                                    if message.isPriority { Text("Set normal priority") }
                                    else { Text("Set high priority") }
                                }
                                Divider()
                                Button("Move to front") { TaskQueue.move(message.id, to: .first, in: &session.queued) }
                                Button("Move up") { TaskQueue.move(message.id, to: .up, in: &session.queued) }
                                Button("Move down") { TaskQueue.move(message.id, to: .down, in: &session.queued) }
                                Button("Move to end") { TaskQueue.move(message.id, to: .last, in: &session.queued) }
                                if !message.automation {
                                    Button("Edit queued message…") {
                                        session.queuePaused = true
                                        editingMessage = message
                                    }
                                }
                            }
                            .transition(.opacity.combined(with: .move(edge: .bottom)))
                        }
                    }
                    .sheet(item: $editingMessage) { message in
                        QueueEdit(session: session, message: message)
                    }
                    .modifier(ConversationColumn())
                    .padding(.horizontal, 24)
                    .padding(.top, 20)
                    .padding(.bottom, 10)
                    // The end right under the last line: inside the stack it took the stack's spacing too, and the
                    // answer ended well above the message field.
                    Color.clear.frame(height: 1).id("end")
                  }
                }
                .overlay(alignment: .bottomTrailing) {
                    if !atEnd && !scrollingByHand {
                        Button { returnToEnd(proxy) } label: {
                            Image(systemName: "arrow.down").frame(width: 26, height: 26)
                        }
                        .buttonStyle(.glass)
                        .buttonBorderShape(.circle)
                        .accessibilityLabel("Go to latest message")
                        .help("Go to latest message")
                        .padding(12)
                    }
                }
                .background {
                    Color.clear
                        .onAppear { session.showChat(chatID) }
                        .onChange(of: !atEnd || scrollingByHand, initial: true) { _, reading in
                            followsEnd = !reading
                            session.setReading(reading, in: chatID)
                        }
                        .onDisappear { session.hideChat(chatID) }
                        .id(ObjectIdentifier(session))
                }
                // Opens at the end and stays there as the content grows, without a scroll per word; a conversation
                // shorter than the window starts at its top instead of hanging at the bottom (docs/DESIGN.md).
                .scrollPosition($position)
                .defaultScrollAnchor(.bottom, for: .initialOffset)
                // Kept to the end as it grows only while the reader is there: reading further up, the text stays put.
                .defaultScrollAnchor(atEnd ? .bottom : .top, for: .sizeChanges)
                .defaultScrollAnchor(.top, for: .alignment)
                // Layout changes (especially folding completed tool output) move the offset too.
                // Only a gesture or its momentum can change whether we follow the conversation.
                .onScrollPhaseChange { _, phase, context in
                    switch phase {
                    case .tracking, .interacting, .decelerating:
                        session.setScrolling(true, in: chatID)
                        scrollingByHand = true
                    case .animating:
                        session.setScrolling(true, in: chatID)
                        scrollingByHand = false
                    default:
                        if scrollingByHand {
                            atEnd = Self.nearEnd(context.geometry)
                            session.readingOffset = atEnd ? nil : max(0, context.geometry.visibleRect.minY)
                        }
                        scrollingByHand = false
                        session.setScrolling(false, in: chatID)
                    }
                }
                .onScrollGeometryChange(for: Bool.self) { geometry in
                    Self.nearEnd(geometry)
                } action: { _, nearEnd in
                    if scrollingByHand { atEnd = nearEnd }
                }
                // A large final layout can settle after the scroll anchor was applied.
                // Correct it once, only for a reader who was following the live response.
                .onChange(of: session.isRunning) { wasRunning, running in
                    guard wasRunning, !running, atEnd, !scrollingByHand else { return }
                    proxy.scrollTo("end", anchor: .bottom)
                }
                .task(id: ObjectIdentifier(session)) {
                    session.setScrolling(false, in: chatID)
                    scrollingByHand = false
                    atEnd = session.readingOffset == nil
                    await Task.yield()
                    guard !Task.isCancelled, !scrollingByHand else { return }
                    if let offset = session.readingOffset {
                        position.scrollTo(y: offset)
                    } else {
                        proxy.scrollTo("end", anchor: .bottom)
                    }
                }
                #if DEBUG
                // Record geometry and display callbacks in demo runs so the live output and the fold can be checked frame by frame.
                .onScrollGeometryChange(for: CGPoint.self) { geometry in
                    guard ChatScrollTrace.enabled else { return .zero }
                    return CGPoint(x: geometry.visibleRect.maxY, y: geometry.contentSize.height)
                } action: { _, point in
                    FileHandle.standardError.write(Data("scroll \(CACurrentMediaTime()) \(point.x) \(point.y)\n".utf8))
                }
                .onDisappear {
                    streamMeter?.stop()
                    streamMeter = nil
                }
                .onChange(of: session.isRunning, initial: true) { wasRunning, running in
                    guard ChatScrollTrace.enabled else { return }
                    if running, !UserDefaults.standard.bool(forKey: "StudioTestReading") {
                        streamMeter?.stop()
                        streamMeter = FrameMeter(view: NSApp.windows.first { $0.identifier?.rawValue == "main" }?.contentView)
                        streamMeter?.measuring = true
                    }
                    guard wasRunning, !running else { return }
                    if let meter = streamMeter {
                        meter.stop()
                        streamMeter = nil
                        FileHandle.standardError.write(Data("display \(meter.summary)\n".utf8))
                    }
                    FileHandle.standardError.write(Data("stream-finished\n".utf8))
                }
                .task(id: ObjectIdentifier(session)) {
                    guard ChatScrollTrace.enabled, UserDefaults.standard.bool(forKey: "StudioTestReading") else { return }
                    let meter = FrameMeter(view: NSApp.windows.first { $0.identifier?.rawValue == "main" }?.contentView)
                    meter.measuring = true
                    defer { meter.stop() }
                    do {
                        try await Task.sleep(for: .seconds(7))
                        FileHandle.standardError.write(Data("opening \(meter.summary)\n".utf8))
                        let scroll = FrameMeter(view: NSApp.windows.first { $0.identifier?.rawValue == "main" }?.contentView)
                        defer { scroll.stop() }
                        scroll.measuring = true
                        atEnd = false
                        withAnimation(.linear(duration: 0.75)) { proxy.scrollTo("top", anchor: .top) }
                        try await Task.sleep(for: .seconds(1))
                        scroll.measuring = false
                        let parked = FrameMeter(view: NSApp.windows.first { $0.identifier?.rawValue == "main" }?.contentView)
                        defer { parked.stop() }
                        parked.measuring = true
                        FileHandle.standardError.write(Data("reading-start\n".utf8))
                        try await Task.sleep(for: .seconds(5))
                        parked.stop()
                        FileHandle.standardError.write(Data("parked \(parked.summary)\n".utf8))
                        FileHandle.standardError.write(Data("reading-end\n".utf8))
                        scroll.measuring = true
                        returnToEnd(proxy)
                        try await Task.sleep(for: .milliseconds(500))
                        scroll.stop()
                        FileHandle.standardError.write(Data("scrolling \(scroll.summary)\n".utf8))
                        try await Task.sleep(for: .milliseconds(2500))
                        FileHandle.standardError.write(Data("resume \(meter.summary)\n".utf8))
                    } catch { return }
                }
                // `-StudioConversationTop YES` shows the conversation from its start, for screenshots of its history.
                .task {
                    guard UserDefaults.standard.bool(forKey: "StudioConversationTop") else { return }
                    try? await Task.sleep(for: .seconds(2))
                    guard !Task.isCancelled else { return }
                    atEnd = false
                    proxy.scrollTo("top", anchor: .top)
                }
                #endif
                // Explicit sends may return to the bottom. Streaming uses only the size-change anchor.
                .onChange(of: [session.queued.count, session.addedCount, session.turnCount]) { old, new in
                    let sent = new[0] > old[0] || new[1] > old[1]
                    let asked = new[2] > old[2] && session.turns.last?.unprompted == false
                    guard sent || asked else { return }
                    returnToEnd(proxy)
                }
            }
            // The question and the agents' line share one stack and one animation, so neither slides over the other.
            VStack(spacing: 8) {
                if session.pauseRequested {
                    HStack {
                        Text(session.waitingAtStep ? "Paused between steps" : "Pausing after the current step")
                        Spacer()
                        Button("Resume from this step", action: session.toggleStepPause)
                    }.font(.callout)
                }
                if let approval = session.approval {
                    ApprovalCard(approval: approval, isTask: session.scope != .chats) { choice in
                        guard session.approval?.id == approval.id else { return }
                        session.resolve(choice)
                    }
                        .transition(.move(edge: .bottom).combined(with: .opacity))
                }
                if AgentDock.shows(session, subtasks: subtasks) {
                    AgentDock(session: session, subtasks: subtasks, open: openTask)
                        .transition(.opacity)
                }
            }
            .frame(maxWidth: PageWidth.reading.rawValue)
            .padding(.horizontal, 24)
            .padding(.bottom, session.approval != nil || AgentDock.shows(session, subtasks: subtasks) ? 8 : 0)
            .zIndex(1)
            ChatComposer(session: session, agents: agents, send: send, commands: commands, startSubtask: startSubtask)
                .id(ObjectIdentifier(session))
                .frame(maxWidth: PageWidth.reading.rawValue)
                .padding(.horizontal, 24)
                .padding(.bottom, 16)
        }
        // A question from the agent rises over the field and goes back down when answered; the agents' line and
        // the messages waiting slide in and out rather than popping.
        .animation(reduceMotion ? nil : .smooth(duration: 0.2), value: session.approval != nil)
        .animation(reduceMotion ? nil : .smooth(duration: 0.2), value: AgentDock.shows(session, subtasks: subtasks))
    }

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
}

/// The message field and what goes with it — files, the agents an @ calls, the messages waiting, dictation — a view
/// of its own, so typing redraws it alone and not the conversation above.
struct ChatComposer: View {
    let session: AgentSession
    let agents: [AgentProfile]
    var send: ((String, [URL]) -> Void)?
    var commands = ChatCommandContext()
    var startSubtask: ((String, [URL]) -> Bool)?
    /// What is typed and not sent yet, kept with the conversation: switching to another task and back left it empty
    /// (the user, 2026-12-14).
    private var draft: String {
        get { session.draft }
        nonmutating set { session.draft = newValue }
    }
    /// Files to go with the next message: chosen, dropped on the chat or pasted.
    private var attachments: [URL] {
        get { session.draftFiles }
        nonmutating set { session.draftFiles = newValue }
    }
    @State private var choosesFiles = false
    @State private var isDropTarget = false
    /// What Send does while the agent works, set in Settings → Agents at Work.
    @AppStorage(WhileWorking.key) private var whileWorking = WhileWorking.add
    /// Takes ⌘V in the composer when the clipboard holds files or a picture, which a text field won't paste.
    @State private var pasteMonitor: Any?
    /// What was typed before dictation started; the dictated text follows it.
    @State private var draftBeforeVoice = ""
    @State private var voice = VoiceInput()
    @FocusState private var composerFocused: Bool
    /// The suggestion picked with ↑ and ↓ while an @ is being typed.
    @State private var mentionPick = 0
    /// The command picked with ↑ and ↓ while a / is being typed.
    @State private var slashPick = 0
    /// The draft the list of commands was closed for with Esc: it stays closed until the draft changes.
    @State private var slashClosedFor: String?
    /// What the last command said, over the field.
    @State private var commandNote: ChatCommandNote?

    var body: some View {
        composer
            .onDrop(of: [.fileURL], isTargeted: $isDropTarget, perform: drop)
            .animation(.snappy, value: session.queued.map(\.id))
            .animation(.snappy, value: attachments)
            .animation(.snappy, value: commandNote)
            .onChange(of: agents, initial: true) { refreshAgent() }
            .onChange(of: session.isRunning) { refreshAgent() }
            .onChange(of: ObjectIdentifier(session)) { refreshAgent() }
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
                guard composerFocused, ChatView<EmptyView>.isPaste(event), pasteFiles() else { return event }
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

    /// The commands there are for the agent now.
    private var slashCommands: [SlashCommand] { ChatCommands.available(session, context: commands) }

    /// The commands, or their argument's values, offered for what is typed; empty unless a / starts the message.
    private var slashCompletions: [SlashCompletion] {
        guard draft.hasPrefix("/"), slashClosedFor != draft else { return [] }
        return SlashCommands.completions(for: draft, commands: slashCommands)
    }

    private func moveSlashPick(_ step: Int) -> KeyPress.Result {
        let count = slashCompletions.count
        guard count > 0 else { return .ignored }
        slashPick = (slashPick + step + count) % count
        return .handled
    }

    /// Puts the command picked in the field; `runs`: one that is whole runs at once, as Return does.
    private func acceptSlash(runs: Bool) -> KeyPress.Result {
        let completions = slashCompletions
        guard !completions.isEmpty else { return .ignored }
        take(completions[min(slashPick, completions.count - 1)], runs: runs)
        return .handled
    }

    private func take(_ completion: SlashCompletion, runs: Bool) {
        draft = completion.replacement
        slashPick = 0
        if runs, completion.isComplete { submit() }
    }

    /// Esc closes the list of commands, else what a command said.
    private func escape() -> KeyPress.Result {
        if !slashCompletions.isEmpty {
            slashClosedFor = draft
            return .handled
        }
        if commandNote != nil {
            commandNote = nil
            return .handled
        }
        return .ignored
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
            ScrollViewReader { proxy in
                ScrollView {
                    VStack(alignment: .leading, spacing: 2) {
                        ForEach(Array(matches.enumerated()), id: \.element.id) { index, agent in
                            mentionRow(agent, selected: index == min(mentionPick, matches.count - 1))
                                .id(agent.id)
                        }
                    }
                }
                .frame(height: CGFloat(min(matches.count, 5) * 30 - 2))
                .scrollBounceBehavior(.basedOnSize)
                .onChange(of: matches[min(mentionPick, matches.count - 1)].id) { _, id in
                    proxy.scrollTo(id)
                }
            }
            .padding(.top, 4)
            .transition(.opacity.combined(with: .move(edge: .bottom)))
        }
    }

func mentionRow(_ agent: AgentProfile, selected: Bool) -> some View {
        Button { complete(agent) } label: {
            HStack(spacing: 8) {
                AgentAvatar(agentID: agent.id, size: 20)
                Text(verbatim: "@" + agent.id).fontWeight(.medium).lineLimit(1)
                if agent.displayName.caseInsensitiveCompare(agent.id) != .orderedSame {
                    Text(verbatim: agent.displayName).foregroundStyle(.secondary).lineLimit(1)
                }
                Spacer()
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .contentShape(Rectangle())
            .background(selected ? StudioColor.accent.opacity(0.18) : .clear,
                        in: RoundedRectangle(cornerRadius: 6, style: .continuous))
        }
        .buttonStyle(.plain)
    }

    private var composer: some View {
        VStack(alignment: .leading, spacing: 8) {
            if !session.isRunning && !agents.contains(where: { $0.id == session.agent.id }) {
                Label("Agent @\(session.agent.id) is unavailable", systemImage: "exclamationmark.triangle")
                    .font(.callout)
                    .foregroundStyle(StudioColor.waiting)
            }
            if let note = commandNote {
                ChatCommandNoteView(note: note) { commandNote = nil }
            }
            VStack(alignment: .leading, spacing: 6) {
                let completions = slashCompletions
                if !completions.isEmpty {
                    SlashCompletionList(completions: completions, picked: slashPick) { take($0, runs: true) }
                }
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
                    TextField(voice.isListening ? "Listening…" : "Message \("@" + session.agent.id)…", text: Binding(get: { session.draft }, set: { session.draft = $0 }), axis: .vertical)
                        .textFieldStyle(.plain)
                        .lineLimit(1...8)
                        .focused($composerFocused)
                        .onSubmit { submit() }
                        // An @ or a / being typed: ↑ and ↓ go through the agents or the commands, Tab puts the one
                        // picked in, Return too — and runs a command that is whole —, Esc closes the list.
                        .onKeyPress(.upArrow) { moveSlashPick(-1) == .handled ? .handled : moveMentionPick(-1) }
                        .onKeyPress(.downArrow) { moveSlashPick(1) == .handled ? .handled : moveMentionPick(1) }
                        .onKeyPress(.tab) { acceptSlash(runs: false) == .handled ? .handled : acceptMention() }
                        .onKeyPress(.return) { acceptSlash(runs: true) == .handled ? .handled : acceptMention() }
                        .onKeyPress(.escape) { escape() }
                        .onChange(of: mentionTyped) { mentionPick = 0 }
                        .onChange(of: draft) {
                            slashPick = 0
                            if slashClosedFor != nil, slashClosedFor != draft { slashClosedFor = nil }
                            // The models to offer after /model, asked of the providers once.
                            if draft.hasPrefix("/mo"), ChatCommands.choosesModel(session) {
                                ProviderModels.shared.load(ProviderKind.allCases.filter(\.isReady))
                            }
                        }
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
                    if session.isRunning, canSend {
                        // Written while the agent works: the other way first, on ⌥⌘↩…
                        if let other = otherWhileWorking {
                            Button { submit(as: other) } label: {
                                Image(systemName: other.symbol)
                                    .font(.body.weight(.semibold))
                                    .frame(width: 30, height: 30)
                                    .background(StudioColor.accent.opacity(0.15), in: Circle())
                            }
                            .buttonStyle(.plain)
                            .foregroundStyle(StudioColor.accent)
                            .keyboardShortcut(.return, modifiers: [.command, .option])
                            .help(other.help + " (⌥⌘↩)")
                            .accessibilityLabel(other.title)
                        }
                        // …then the one chosen in Settings, on ⌘↩ and Return.
                        Button { submit() } label: {
                            Image(systemName: chosenWhileWorking.symbol)
                                .font(.body.weight(.semibold))
                                .foregroundStyle(.white)
                                .frame(width: 30, height: 30)
                                .background(StudioColor.accent, in: Circle())
                        }
                        .buttonStyle(.plain)
                        .keyboardShortcut(.return, modifiers: .command)
                        .help(chosenWhileWorking.help + " (⌘↩)")
                        .accessibilityLabel(chosenWhileWorking.title)
                    }
                    if session.canStop {
                        if session.runtimeTurnOpen {
                            Button(action: session.toggleStepPause) {
                                Image(systemName: session.pauseRequested ? "play.fill" : "pause.fill")
                                    .frame(width: 26, height: 30)
                            }
                            .buttonStyle(.borderless)
                            .help(session.pauseRequested ? "Resume from this step" : "Pause before the next request or tool")
                            .accessibilityLabel(session.pauseRequested ? "Resume from this step" : "Pause before the next request or tool")
                        }
                        Button(action: session.stopByUser) {
                            Image(systemName: "stop.fill")
                                .frame(width: 30, height: 30)
                        }
                        .buttonStyle(.borderless)
                        .help("Stop the agent")
                        .accessibilityLabel("Stop the agent")
                    }
                    if !session.isRunning {
                        Button { submit() } label: {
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
            .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(isDropTarget ? StudioColor.accent : voice.isListening ? StudioColor.failure.opacity(0.6) : .clear,
                              lineWidth: isDropTarget ? 2 : 1))
            HStack(spacing: 12) {
                AgentAndModelMenu(session: session, agents: agents)
                    .id(session.agent.id)
                ModeMenu(session: session)
                EngineCheckNote(session: session)
                AgentActivityLabel(session: session).lineLimit(1).foregroundStyle(.secondary)
                Spacer()
                if let error = voice.errorMessage {
                    Text(verbatim: error)
                        .foregroundStyle(StudioColor.waiting)
                        .lineLimit(2)
                }
                // The keys are the send and dictation buttons' help now: a line of its own under the composer was one
                // thing too many around it (an audit, 2026-12-16).
            }
            .font(.caption)
            .padding(.horizontal, 6)
        }
    }

    private func refreshAgent() {
        guard !session.isRunning, let current = agents.first(where: { $0.id == session.agent.id }),
              current != session.agent else { return }
        session.agent = current
    }

    private var canSend: Bool {
        (session.isRunning || agents.contains { $0.id == session.agent.id }) &&
            (!draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !attachments.isEmpty)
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
        guard ChatView<EmptyView>.pastesPicture(pasteboard), let image = NSImage(pasteboard: pasteboard), let tiff = image.tiffRepresentation,
              let png = NSBitmapImageRep(data: tiff)?.representation(using: .png, properties: [:]) else { return false }
        let file = FileManager.default.temporaryDirectory.appending(path: "Pasted \(UUID().uuidString.prefix(8)).png")
        guard (try? png.write(to: file)) != nil else { return false }
        attach([file])
        return true
    }

    /// What Send does now while the agent works: the choice in Settings, a subtask only where there are subtasks.
    private var chosenWhileWorking: WhileWorking { whileWorking == .subtask && startSubtask == nil ? .add : whileWorking }

    /// The second button's: a subtask beside the work, or into the work when subtasks are what Send makes.
    private var otherWhileWorking: WhileWorking? {
        chosenWhileWorking == .subtask ? .add : startSubtask != nil ? .subtask : nil
    }

    /// What is written goes to a new subtask of the task, with its own agent, while this work goes on.
    private func submitAsSubtask() {
        guard canSend, let startSubtask else { return }
        if voice.isListening { voice.stop() }
        guard startSubtask(draft.trimmingCharacters(in: .whitespacesAndNewlines), attachments) else { return }
        draft = ""
        draftBeforeVoice = ""
        attachments = []
    }

    /// Sends the draft; while the agent works, as `action` says, else as chosen in Settings.
    private func submit(as action: WhileWorking? = nil) {
        guard canSend else { return }
        let action = action ?? chosenWhileWorking
        if voice.isListening { voice.stop() }
        // A command runs here and isn't sent; `//` or a space before a / sends the text.
        let available = slashCommands
        let original = draft
        switch SlashCommands.parse(draft, commands: available) {
        case .command(let name, let argument):
            let note = ChatCommands.run(name, argument: argument, session: session, context: commands, commands: available) { question, files in
                if let send { send(question, files) } else { session.ask(question, files: files) }
            }
            commandNote = note
            // A command that went wrong stays in the field, to be put right.
            if case .error = note { return }
            draft = ""
            draftBeforeVoice = ""
            return
        case .unknown(let name):
            commandNote = .error(String(localized: "No command /\(name). Type / for the list, or begin with // to send it as text."))
            return
        case .text(let text):
            draft = text
            commandNote = nil
        }
        // Keep explicit send-as-text escapes, attachments and in-flight instructions on their normal path.
        if attachments.isEmpty, !session.canStop, original == draft, original.first?.isWhitespace != true,
           let request = TaskRecap(draft), let local = commands.recap?(request) {
            commandNote = local
            draft = ""
            draftBeforeVoice = ""
            return
        }
        if attachments.isEmpty, original == draft, original.first?.isLetter == true,
           let workAlone = session.workAlone, TaskExecution.requestsStopAll(draft) {
            workAlone()
            session.holdAutomaticTurns()
            if session.canStop { session.stopByUser() }
            commandNote = .info(String(localized: "Stop requested for all task agents. Automatic delegation is off."))
            draft = ""
            draftBeforeVoice = ""
            return
        }
        let solo = session.workAlone != nil && original == draft && TaskExecution.requestsSolo(draft)
        if solo { session.workAlone?() }
        // A command ran above whatever Send does; text may make a subtask.
        if !solo, session.isRunning, action == .subtask, startSubtask != nil {
            submitAsSubtask()
            return
        }
        if session.sendQueued == nil, let send { session.sendQueued = { send($0.text, $0.files) } }
        // While the agent works, the message goes into its turn — where the turn can't take it, it waits for its
        // end — or waits for the end when Settings says so.
        if session.isRunning {
            let text = draft.trimmingCharacters(in: .whitespacesAndNewlines), files = attachments
            draft = ""
            attachments = []
            if action == .queue {
                session.queue(text, files: files)
            } else {
                session.interject(text, files: files)
            }
            return
        }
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

/// Page older messages explicitly so the scroll view always has exact heights for the visible history.
struct EarlierTurns: View {
    let count: Int
    @Binding var limit: Int
    var pageSize = 12

    var body: some View {
        if count > limit {
            Button { limit = min(count, limit + pageSize) } label: {
                Label("Show \(min(count - limit, pageSize)) Earlier of \(count - limit)", systemImage: "chevron.up")
            }
            .buttonStyle(.link)
            .font(.callout)
            .frame(maxWidth: .infinity)
        }
    }
}

private struct SessionTurns: View {
    let session: AgentSession
    let showsFinished: Bool
    let afterTurn: ((Date, Date?) -> AnyView?)?
    @State private var limit: Int

    init(session: AgentSession, showsFinished: Bool, afterTurn: ((Date, Date?) -> AnyView?)?) {
        self.session = session
        self.showsFinished = showsFinished
        self.afterTurn = afterTurn
        _limit = State(initialValue: session.historyLimit)
    }

    var body: some View {
        let turns = session.turns
        // Keep the newest turn outside the page budget even when it finishes.
        // Otherwise a long answer can evict the paragraph being read above it.
        let pinned = min(session.firstActiveTurn ?? turns.count, max(0, turns.count - 1))
        let recent = ChatHistoryPage.count(turns.prefix(showsFinished ? pinned : 0)) { turn in
            turn.question.utf8.count + turn.transcript.text.utf8.count + turn.transcript.steps.count * 80
        }
        let visible = max(limit, recent + turns.count - pinned)
        let start = showsFinished ? max(0, turns.count - visible) : (session.firstActiveTurn ?? turns.count)
        if showsFinished, start > 0 {
            EarlierTurns(count: turns.count, limit: Binding(get: { visible }, set: {
                limit = $0
                session.historyLimit = $0
            }), pageSize: ChatHistoryPage.count(turns.prefix(start)) { turn in
                turn.question.utf8.count + turn.transcript.text.utf8.count + turn.transcript.steps.count * 80
            })
        }
        ForEach(turns[start...].enumerated(), id: \.element.id) { offset, turn in
            if showsFinished || !turn.transcript.isFinished && turn.errorMessage == nil {
                TurnView(turn: turn, isLast: turn.id == turns.last?.id && !session.isRunning) {
                    session.ask(String(localized: "Continue."))
                }
                .equatable()
                let next = start + offset + 1
                if let after = afterTurn?(turn.asked, next < turns.count ? turns[next].asked : nil) { after }
            }
        }
    }
}

#if DEBUG
private enum ChatScrollTrace {
    static let enabled = UserDefaults.standard.bool(forKey: "StudioDemo") && UserDefaults.standard.bool(forKey: "StudioTraceScroll")
}
#endif

/// Sidebar changes often leave the reading column at its maximum width.
private struct ConversationColumn: ViewModifier {
    func body(content: Content) -> some View {
        ReadingLayout { content }
    }

    private struct ReadingLayout: Layout {
        struct Cache {
            var width: CGFloat?
            var height: CGFloat = 0
        }

        func makeCache(subviews: Subviews) -> Cache { Cache() }

        func updateCache(_ cache: inout Cache, subviews: Subviews) { cache = Cache() }

        func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout Cache) -> CGSize {
            let maximum = PageWidth.reading.rawValue
            let available = proposal.width.flatMap { $0.isFinite ? $0 : nil } ?? maximum
            let width = min(maximum, available)
            if cache.width != width {
                cache.width = width
                cache.height = subviews[0].sizeThatFits(.init(width: width, height: nil)).height
            }
            return CGSize(width: available, height: cache.height)
        }

        func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout Cache) {
            let width = min(PageWidth.reading.rawValue, bounds.width)
            subviews[0].place(at: CGPoint(x: bounds.midX - width / 2, y: bounds.minY),
                              anchor: .topLeading, proposal: .init(width: width, height: nil))
        }
    }
}
