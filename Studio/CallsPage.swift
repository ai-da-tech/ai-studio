import AVFoundation
import AppKit
import Calls
import Dictation
import Store
import StudioArt
import SwiftUI

/// Calls: recording one — both sides transcribed on this Mac as they speak, hints from an agent on what was said or
/// on words selected — and every one recorded, with its summary and the tasks that came of it.
struct CallsPage: View {
    let calls: CallRecorder
    let projects: ProjectList
    let workspaces: TaskWorkspaces
    @AppStorage("ShowsMeetingList") private var showsList = true

    var body: some View {
        SectionPage(title: "Calls", subtitle: "Heard on this Mac; hints, summaries and tasks come from an agent") {
            VStack(spacing: 0) {
                if let error = calls.errorMessage {
                    HStack {
                        Label(error, systemImage: "exclamationmark.triangle")
                            .font(.caption).foregroundStyle(StudioColor.failure).lineLimit(2)
                        Spacer()
                        Button { calls.errorMessage = nil } label: { Image(systemName: "xmark") }
                            .buttonStyle(.borderless)
                            .accessibilityLabel("Dismiss")
                    }
                    .padding(.horizontal, 16).padding(.vertical, 8)
                    Rectangle().fill(StudioColor.hairline).frame(height: 1)
                }
                // As Code's file tree: the calls on its side, the chosen one in the middle.
                ProjectNavigatorSplit(shown: $showsList) {
                    detail
                } navigator: {
                    NavigatorPanel(title: "Calls (\(calls.meetings.count))", symbol: "phone", dense: false) {
                        MeetingList(calls: calls, projects: projects)
                    }
                }
            }
        } accessory: {
            // Recording and its settings on the window's line, as every page's actions are (docs/DESIGN.md).
            HStack(spacing: 8) {
                RecordBar(calls: calls, projects: projects)
                PanelToggle(side: .navigator, shown: $showsList, help: "Show or hide the calls (⌥⌘0)")
            }
        }
        #if DEBUG
        // `-StudioDemoCall YES` shows a call in progress; `-StudioSheet callTasks` the tasks of the first call.
        .task {
            for _ in 0..<20 where calls.meetings.isEmpty { try? await Task.sleep(for: .milliseconds(250)) }
            if UserDefaults.standard.bool(forKey: "StudioDemoCall") { calls.showDemoCall() }
            if DebugSheet.wants("callTasks"), let meeting = calls.meetings.first(where: { !$0.isRecording }) {
                calls.selected = meeting.id
                calls.showDemoProposals(for: meeting)
            }
        }
        #endif
    }

    @ViewBuilder private var detail: some View {
        if let id = calls.selected ?? calls.meetings.first?.id, let meeting = calls.meetings.first(where: { $0.id == id }) {
            MeetingDetail(meeting: calls.current?.id == meeting.id ? calls.current ?? meeting : meeting, calls: calls, projects: projects, workspaces: workspaces)
                .id(meeting.id)
        } else {
            ContentUnavailableView {
                Label("No calls yet", systemImage: "phone.and.waveform")
            } description: {
                Text("Start recording when a call begins: what you and the others say turns into text here, on this Mac. Select words to get a hint from the agent; when the call ends, it sums it up and finds the tasks.")
            } actions: {
                Button("Record Call", systemImage: "record.circle", action: calls.start)
                    .disabled(calls.state != .idle)
            }
        }
    }
}

/// Start and stop on the window's line; where the others are heard, the agent, the project and the options in one
/// menu beside it.
private struct RecordBar: View {
    @Bindable var calls: CallRecorder
    let projects: ProjectList
    @AppStorage(CallWatcher.enabledKey) private var offers = true
    @Environment(\.openSettings) private var openSettings

    var body: some View {
        HStack(spacing: 8) {
            if calls.isRecording {
                RecordingDot()
                if let current = calls.current {
                    Text(current.startedAt, style: .timer).font(.callout.monospacedDigit()).foregroundStyle(.secondary)
                } else {
                    Text("Starting…").foregroundStyle(.secondary)
                }
                Button("Stop", systemImage: "stop.fill", action: calls.stop)
                    .labelStyle(.titleAndIcon)
                    .buttonStyle(.glassProminent)
                    .tint(StudioColor.failure)
                    .disabled(calls.state != .recording)
                    .keyboardShortcut(".", modifiers: [.command, .shift])
            } else {
                Menu {
                    Picker("Hear the Others In", selection: $calls.source) {
                        ForEach(calls.runningApps) { app in Text(verbatim: app.title).tag(app) }
                        if case .app = calls.source, !calls.runningApps.contains(calls.source) {
                            Text(verbatim: calls.source.title).tag(calls.source)
                        }
                        Divider()
                        Text("The Whole Mac").tag(CallSource.wholeMac)
                        Text("No One: the Microphone Only").tag(CallSource.microphoneOnly)
                    }
                    Picker("Agent", selection: $calls.agentID) {
                        ForEach(StudioAgents.own) { agent in Text(verbatim: "@" + agent.id).tag(agent.id) }
                    }
                    Picker("Project", selection: $calls.projectID) {
                        Text("None").tag(UUID?.none)
                        ForEach(projects.projects) { project in Text(verbatim: project.name).tag(UUID?.some(project.id)) }
                    }
                    Divider()
                    Toggle("Hints by Themselves", isOn: $calls.hintsOn)
                    Toggle("Keep the Audio", isOn: $calls.keepsAudio)
                    Toggle("Offer to Record Calls", isOn: $offers)
                    Divider()
                    Button("Language and Glossary…") { SettingsPage.dictation.open(with: openSettings) }
                } label: {
                    Label("Options", systemImage: "slider.horizontal.3")
                }
                .fixedSize()
                .help("Where the others are heard — an app’s sound or the whole Mac’s needs Screen & System Audio Recording permission — the agent that hints and sums up, the project the tasks go to, and the options")
                .task { await calls.findApps() }
                Button("Record Call", systemImage: "record.circle", action: calls.start)
                    .labelStyle(.titleAndIcon)
                    .buttonStyle(.glassProminent)
                    .tint(StudioColor.failure)
                    .disabled(calls.state != .idle)
                    .keyboardShortcut("r", modifiers: [.command, .shift])
                    .help("Record a call: \(calls.source.title), and your microphone")
            }
        }
        .onChange(of: offers) {
            if offers { AppDelegate.current?.callWatcher?.start() } else { AppDelegate.current?.callWatcher?.stopWatching() }
        }
    }
}

extension CallSource {
    /// How the source reads in a menu.
    var title: String {
        switch self {
        case .microphoneOnly: String(localized: "the microphone only")
        case .app(_, let name): name
        case .wholeMac: String(localized: "the whole Mac")
        }
    }
}

struct RecordingDot: View {
    @State private var on = true

    var body: some View {
        Circle()
            .fill(StudioColor.failure)
            .frame(width: 10, height: 10)
            .opacity(on ? 1 : 0.3)
            .animation(.easeInOut(duration: 0.8).repeatForever(), value: on)
            .onAppear { on = false }
            .accessibilityLabel("Recording")
    }
}

private struct MeetingList: View {
    let calls: CallRecorder
    let projects: ProjectList

    var body: some View {
        List(selection: Binding(get: { calls.selected ?? calls.meetings.first?.id }, set: { calls.selected = $0 })) {
            ForEach(calls.meetings) { meeting in
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 6) {
                        if meeting.isRecording { Circle().fill(StudioColor.failure).frame(width: 6, height: 6) }
                        Text(verbatim: meeting.title).lineLimit(1)
                    }
                    HStack(spacing: 6) {
                        Text(meeting.startedAt, format: .dateTime.day().month().hour().minute())
                        if let end = meeting.endedAt {
                            Text(verbatim: Duration.seconds(end.timeIntervalSince(meeting.startedAt)).formatted(.units(allowed: [.hours, .minutes], width: .abbreviated)))
                        }
                        if let project = projects.projects.first(where: { $0.id == meeting.projectID }) {
                            Text(verbatim: project.name).lineLimit(1)
                        }
                        if !meeting.summary.isEmpty { Image(systemName: "text.badge.checkmark").accessibilityLabel("Summed up") }
                    }
                    .font(.caption)
                    .foregroundStyle(.secondary)
                }
                .tag(meeting.id)
                .contextMenu {
                    Button("Delete Call", role: .destructive) { calls.remove(meeting) }
                        .disabled(meeting.id == calls.current?.id)
                }
            }
        }
    }
}

/// One call: its title, project and topic over the transcript, which can be selected to ask about; beside it the
/// hints, the summary and the tasks.
struct MeetingDetail: View {
    let meeting: Meeting
    let calls: CallRecorder
    let projects: ProjectList
    let workspaces: TaskWorkspaces
    @State private var lines: [MeetingLine] = []
    @State private var title = ""
    @State private var topic = ""
    @State private var selection = ""
    @State private var makingTasks = false

    private var isCurrent: Bool { meeting.id == calls.current?.id }

    var body: some View {
        VStack(spacing: 0) {
            header
            Rectangle().fill(StudioColor.hairline).frame(height: 1)
            GeometryReader { bounds in
                let stacked = bounds.size.width < 600
                RememberedSplit(storageKey: stacked ? "CallNotesVertical" : "CallNotesHorizontal",
                                minLeading: stacked ? 180 : 320, minTrailing: stacked ? 140 : 260,
                                defaultFraction: 0.4, vertical: stacked) {
                    VStack(spacing: 0) {
                        if lines.isEmpty && (!isCurrent || calls.live.values.allSatisfy(\.isEmpty)) {
                            if isCurrent {
                                ContentUnavailableView("Listening…", systemImage: "waveform", description: Text("What is said shows here as it is heard."))
                            } else {
                                ContentUnavailableView("Nothing was heard", systemImage: "waveform")
                            }
                        } else {
                            CallTranscriptView(lines: lines, live: isCurrent ? calls.live : [:], selection: $selection) { askAboutSelection() }
                        }
                        Rectangle().fill(StudioColor.hairline).frame(height: 1)
                        askBar
                    }
                    .frame(maxWidth: .infinity)
                } trailing: {
                    ScrollView {
                        VStack(alignment: .leading, spacing: 20) {
                            hints
                            if !isCurrent {
                                summary
                                tasks
                                MeetingAudio(id: meeting.id)
                            }
                        }
                        .padding(16)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
            }
            .frame(minHeight: 0, maxHeight: .infinity)
        }
        .onAppear {
            title = meeting.title
            topic = isCurrent ? calls.topic : meeting.topic
        }
        #if DEBUG
        .onChange(of: calls.proposals[meeting.id] != nil, initial: true) { _, proposed in
            if DebugSheet.wants("callTasks"), proposed { makingTasks = true }
        }
        #endif
        .task(id: meeting.id) {
            await calls.watchLines(of: meeting.id) { self.lines = $0 }
        }
        .sheet(isPresented: $makingTasks) {
            CallTasksSheet(meeting: meeting, calls: calls, projects: projects, workspaces: workspaces)
        }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 10) {
                TextField("Title", text: $title)
                    .textFieldStyle(.plain)
                    .font(.title3.weight(.semibold))
                    .onSubmit { calls.rename(meeting, to: title) }
                Spacer()
                Picker("Project", selection: Binding(get: { meeting.projectID }, set: { calls.setProject($0, of: meeting) })) {
                    Text("No Project").tag(UUID?.none)
                    ForEach(projects.projects) { project in Text(verbatim: project.name).tag(UUID?.some(project.id)) }
                }
                .labelsHidden()
                .fixedSize()
                .help("The project the call belongs to: its tasks go there")
            }
            TextField("What the call is about", text: $topic, prompt: Text("What the call is about, for better hints: a job interview for an iOS role"))
                .textFieldStyle(.plain)
                .font(.callout)
                .foregroundStyle(.secondary)
                .onSubmit(saveTopic)
                .onChange(of: topic) { if isCurrent { calls.topic = topic } }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
    }

    private func saveTopic() {
        if isCurrent { calls.topic = topic } else { calls.setTopic(topic, of: meeting) }
    }

    /// Asking the agent: about the words selected, or what the others said last.
    private var askBar: some View {
        HStack(spacing: 8) {
            Button("Hint for Selection", systemImage: "sparkles", action: askAboutSelection)
                .disabled(selection.isEmpty || calls.isHinting(meeting))
                .keyboardShortcut("h", modifiers: [.command, .shift])
                .help("The agent explains the words selected in the transcript, or gives an answer to say (⌘⇧H)")
            if isCurrent {
                Button("Hint on the Last Words", systemImage: "text.bubble") { calls.hintOnLastWords() }
                    .disabled(calls.isHinting(meeting))
                    .help("The agent reads what was said last and suggests what to answer")
            }
            Spacer()
            Text(selection.isEmpty ? String(localized: "Select words to ask about them") : String(localized: "\(selection.count) characters selected"))
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .controlSize(.small)
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .studioGlassBar()
    }

    private func askAboutSelection() {
        guard !selection.isEmpty else { return }
        calls.hint(about: selection, in: meeting)
    }

    @ViewBuilder private var hints: some View {
        let shown = calls.hints(of: meeting)
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("Hints").font(.headline)
                Text(verbatim: "@" + calls.agent.id).font(.caption).foregroundStyle(.secondary)
                Spacer()
                if calls.isHinting(meeting) { ProgressView().controlSize(.small) }
            }
            if shown.isEmpty {
                Text(isCurrent && calls.hintsOn ? "Hints come when the others ask or bring something up, and when you select words and ask."
                     : "Select words in the transcript and ask, and the agent explains them or gives an answer to say.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            ForEach(shown) { hint in HintCard(hint: hint) }
        }
    }

    @ViewBuilder private var summary: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("Summary").font(.headline)
                Spacer()
                if calls.summarizing.contains(meeting.id) {
                    ProgressView().controlSize(.small)
                } else if !lines.isEmpty {
                    Button(meeting.summary.isEmpty ? "Sum Up" : "Sum Up Again", systemImage: "sparkles") { calls.summarize(meeting) }
                        .controlSize(.small)
                        .help("The agent reads the transcript and writes what came of the call. The transcript goes to its model.")
                }
            }
            if !meeting.summary.isEmpty {
                Text(Self.markdown(meeting.summary))
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(12)
                    .background(.quaternary.opacity(0.3), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            } else if !calls.summarizing.contains(meeting.id) {
                Text(lines.isEmpty ? "Nothing to sum up." : "Not summed up yet.").font(.callout).foregroundStyle(.secondary)
            }
        }
    }

    @ViewBuilder private var tasks: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Tasks").font(.headline)
            Text("The agent finds the work that came of the call; you pick what becomes tasks, and in which project.")
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Button("Create Tasks…", systemImage: "checklist") {
                if calls.proposals[meeting.id] == nil {
                    calls.proposeTasks(for: meeting, project: projects.projects.first { $0.id == meeting.projectID })
                }
                makingTasks = true
            }
            .disabled(lines.isEmpty || projects.projects.isEmpty)
            .help(projects.projects.isEmpty ? "Add a project first: tasks live in projects." : "The transcript and the summary go to the agent’s model")
        }
    }

    /// Inline Markdown, with "- " and "* " list lines shown as bullets: summaries and hints are written as such lists.
    static func markdown(_ text: String) -> AttributedString {
        let text = text.split(separator: "\n", omittingEmptySubsequences: false).map { line in
            for marker in ["- ", "* "] where line.hasPrefix(marker) { return "•  " + line.dropFirst(2) }
            return String(line)
        }.joined(separator: "\n")
        return (try? AttributedString(markdown: text, options: AttributedString.MarkdownParsingOptions(interpretedSyntax: .inlineOnlyPreservingWhitespace))) ?? AttributedString(text)
    }
}

/// A hint, under the words it was asked about.
struct HintCard: View {
    let hint: MeetingHint

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if let quote = hint.quote {
                Text(verbatim: "“" + quote + "”")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(3)
            }
            if hint.text.isEmpty {
                Text("Thinking…").font(.callout).foregroundStyle(.secondary)
            } else {
                Text(MeetingDetail.markdown(hint.text))
                    .font(.callout)
                    .textSelection(.enabled)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(10)
        .background(StudioColor.accent.opacity(0.10), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
    }
}

/// A meeting's kept sound: each side played on its own, and its files in Finder.
private struct MeetingAudio: View {
    let id: Meeting.ID
    @State private var player: AVAudioPlayer?
    @State private var playing: Speaker?

    var body: some View {
        let audio = CallRecorder.audio(of: id)
        if !audio.isEmpty {
            VStack(alignment: .leading, spacing: 8) {
                Text("Audio").font(.headline)
                HStack(spacing: 10) {
                    ForEach(audio, id: \.0) { speaker, file in
                        Button(speaker == .me ? "Me" : "Others", systemImage: playing == speaker ? "pause.fill" : "play.fill") { toggle(speaker, file) }
                    }
                    Spacer()
                    Button { NSWorkspace.shared.activateFileViewerSelecting(audio.map(\.1)) } label: { Image(systemName: "folder") }
                        .help("Show in Finder")
                        .accessibilityLabel("Show in Finder")
                }
                .controlSize(.small)
            }
            .onDisappear { player?.stop() }
            // Back to Play once the side has played to its end.
            .task(id: playing) {
                guard let player, playing != nil else { return }
                while player.isPlaying { try? await Task.sleep(for: .milliseconds(300)) }
                if !Task.isCancelled { playing = nil }
            }
        }
    }

    private func toggle(_ speaker: Speaker, _ file: URL) {
        if playing == speaker {
            player?.stop()
            playing = nil
            return
        }
        player?.stop()
        player = try? AVAudioPlayer(contentsOf: file)
        player?.play()
        playing = player == nil ? nil : speaker
    }
}
