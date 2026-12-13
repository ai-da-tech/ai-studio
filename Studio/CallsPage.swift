import AVFoundation
import AppKit
import Calls
import Store
import StudioArt
import SwiftUI

/// Calls and meetings: recording one, every one recorded, and what was said and came of it.
struct CallsPage: View {
    let calls: CallRecorder
    @AppStorage("ShowsMeetingList") private var showsList = true

    var body: some View {
        SectionPage(title: "Calls", subtitle: "Transcribed on this Mac; only the summary asks a model") {
            VStack(spacing: 0) {
                if let error = calls.errorMessage {
                    Label(error, systemImage: "exclamationmark.triangle")
                        .font(.caption).foregroundStyle(StudioColor.failure).lineLimit(2)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 16).padding(.vertical, 8)
                    Rectangle().fill(StudioColor.hairline).frame(height: 1)
                }
                // As Code's file tree: the calls on its side, the chosen one in the middle.
                ProjectNavigatorSplit(shown: $showsList) {
                    detail
                } navigator: {
                    NavigatorPanel(title: "Calls (\(calls.meetings.count))", symbol: "phone") {
                        MeetingList(calls: calls)
                    }
                }
            }
        } accessory: {
            // Recording and its settings on the window's line, as every page's actions are (docs/DESIGN.md).
            HStack(spacing: 8) {
                RecordBar(calls: calls)
                PanelToggle(side: .navigator, shown: $showsList, help: "Show or hide the calls (⌥⌘0)")
            }
        }
    }

    @ViewBuilder private var detail: some View {
        if let id = calls.selected ?? calls.meetings.first?.id, let meeting = calls.meetings.first(where: { $0.id == id }) {
            MeetingDetail(meeting: meeting, calls: calls)
                .id(meeting.id)
        } else {
            ContentUnavailableView("No calls yet", systemImage: "phone.and.waveform",
                                   description: Text("Start recording when a call begins: what you say and what the others say turn into text here, on this Mac."))
        }
    }
}

/// Start and stop on the window's line; the language, who is heard, the glossary and the options in one menu beside it.
private struct RecordBar: View {
    @Bindable var calls: CallRecorder
    @State private var editsGlossary = false
    @AppStorage(CallWatcher.enabledKey) private var offers = true

    var body: some View {
        HStack(spacing: 8) {
            if calls.isRecording {
                RecordingDot()
                if let current = calls.current {
                    Text(verbatim: current.title).font(.callout.weight(.medium)).lineLimit(1)
                    Text(current.startedAt, style: .timer).font(.callout.monospacedDigit()).foregroundStyle(.secondary)
                } else {
                    Text("Starting…").foregroundStyle(.secondary)
                }
                Button("Stop", systemImage: "stop.fill", action: calls.stop)
                    .labelStyle(.titleAndIcon)
                    .buttonStyle(.borderedProminent)
                    .tint(StudioColor.failure)
                    .disabled(calls.state != .recording)
                    .keyboardShortcut(".", modifiers: [.command, .shift])
            } else {
                Menu {
                    Picker("Language", selection: $calls.language) {
                        ForEach(CallRecorder.languages, id: \.self) { code in
                            Text(verbatim: Locale.current.localizedString(forIdentifier: code) ?? code).tag(code)
                        }
                    }
                    Picker("Hear", selection: $calls.withSystemAudio) {
                        Text("Me and the others").tag(true)
                        Text("The microphone only").tag(false)
                    }
                    Button("Glossary…") { editsGlossary = true }
                    Divider()
                    Toggle("Keep the Audio", isOn: $calls.keepsAudio)
                    Toggle("Offer to Record Calls", isOn: $offers)
                    Toggle("Hints During the Call", isOn: $calls.hintsOn)
                } label: {
                    Label("Options", systemImage: "slider.horizontal.3")
                }
                .fixedSize()
                .help("The language, who is heard — the others are what this Mac plays, which needs Screen & System Audio Recording permission — the glossary, keeping the sound, offers to record and hints during the call")
                Button("Record Call", systemImage: "record.circle", action: calls.start)
                    .labelStyle(.titleAndIcon)
                    .buttonStyle(.borderedProminent)
                    .tint(StudioColor.failure)
                    .disabled(calls.state != .idle)
                    .keyboardShortcut("r", modifiers: [.command, .shift])
            }
        }
        .sheet(isPresented: $editsGlossary) { GlossaryEditor(calls: calls) }
        #if DEBUG
        // `-StudioSheet glossary` opens the glossary, for screenshots.
        .onAppear { if DebugSheet.wants("glossary") { editsGlossary = true } }
        #endif
        .onChange(of: offers) {
            if offers { AppDelegate.current?.callWatcher?.start() } else { AppDelegate.current?.callWatcher?.stopWatching() }
        }
    }
}

/// The calls' glossary: a term a line, and after a colon how it comes out wrong.
private struct GlossaryEditor: View {
    @Bindable var calls: CallRecorder
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Glossary").font(.title3.weight(.semibold))
            Text("Names, products and words of your calls that speech recognition doesn’t know, one a line; it hears them more readily. After a colon, how one comes out wrong, separated by commas: that is put right in the transcript. Lines starting with # are notes.")
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            TextEditor(text: $calls.glossaryText)
                .font(.code())
                .frame(minHeight: 220)
                .overlay(RoundedRectangle(cornerRadius: 6).stroke(StudioColor.hairline))
            Text(verbatim: "Kubernetes: кубер нетис, кубернетис\nai-da: айда")
                .font(.code(-2))
                .foregroundStyle(.secondary)
            HStack {
                Text("\(calls.glossary.terms.count) terms").font(.caption).foregroundStyle(.secondary)
                Spacer()
                Button("Done") { dismiss() }.keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 520)
    }
}

private struct RecordingDot: View {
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
                        if !meeting.summary.isEmpty { Image(systemName: "text.badge.checkmark") }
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

/// One meeting: its summary, then what was said, with what is being said now at the end.
/// A meeting's kept sound: each side played on its own, and its files in Finder.
private struct MeetingAudio: View {
    let id: Meeting.ID
    @State private var player: AVAudioPlayer?
    @State private var playing: Speaker?

    var body: some View {
        let audio = CallRecorder.audio(of: id)
        if !audio.isEmpty {
            HStack(spacing: 10) {
                Text("Audio").font(.headline)
                ForEach(audio, id: \.0) { speaker, file in
                    Button(speaker == .me ? "Me" : "Others", systemImage: playing == speaker ? "pause.fill" : "play.fill") { toggle(speaker, file) }
                        .controlSize(.small)
                }
                Spacer()
                Button("Show in Finder", systemImage: "folder") { NSWorkspace.shared.activateFileViewerSelecting(audio.map(\.1)) }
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

struct MeetingDetail: View {
    let meeting: Meeting
    let calls: CallRecorder
    @State private var lines: [MeetingLine] = []
    @State private var title = ""

    private var isCurrent: Bool { meeting.id == calls.current?.id }

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    TextField("Title", text: $title)
                        .textFieldStyle(.plain)
                        .font(.title2.weight(.semibold))
                        .onSubmit { calls.rename(meeting, to: title) }
                    if isCurrent && calls.hintsOn {
                        VStack(alignment: .leading, spacing: 8) {
                            Text("Hints").font(.headline)
                            CallHintsView(calls: calls)
                        }
                    }
                    summary
                    if !isCurrent { MeetingAudio(id: meeting.id) }
                    VStack(alignment: .leading, spacing: 10) {
                        Text("Transcript").font(.headline)
                        if lines.isEmpty && !isCurrent {
                            Text("Nothing was heard.").foregroundStyle(.secondary)
                        }
                        ForEach(lines) { line in
                            LineRow(speaker: Speaker(rawValue: line.speaker) ?? .others, text: line.text, at: line.start)
                        }
                        if isCurrent {
                            ForEach(Speaker.allCases, id: \.self) { speaker in
                                if let text = calls.live[speaker], !text.isEmpty {
                                    LineRow(speaker: speaker, text: text, at: nil).opacity(0.55)
                                }
                            }
                            Color.clear.frame(height: 1).id("end")
                        }
                    }
                    .textSelection(.enabled)
                }
                .padding(20)
                .pageWidth(.reading, alignment: .leading)
            }
            .onChange(of: lines.count) { if isCurrent { withAnimation { proxy.scrollTo("end", anchor: .bottom) } } }
        }
        .onAppear { title = meeting.title }
        .task(id: meeting.id) {
            await calls.watchLines(of: meeting.id) { self.lines = $0 }
        }
    }

    @ViewBuilder private var summary: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("Summary").font(.headline)
                Spacer()
                if calls.summarizing.contains(meeting.id) {
                    ProgressView().controlSize(.small)
                } else if !isCurrent && !lines.isEmpty {
                    Button(meeting.summary.isEmpty ? "Sum Up" : "Sum Up Again", systemImage: "sparkles") { calls.summarize(meeting) }
                        .controlSize(.small)
                        .help("The default agent reads the transcript and writes what came of the call. The transcript goes to its model.")
                }
            }
            if !meeting.summary.isEmpty {
                Text(Self.markdown(meeting.summary))
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(12)
                    .background(.quaternary.opacity(0.3), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            } else if isCurrent {
                Text("When the call ends, the default agent sums it up.").font(.callout).foregroundStyle(.secondary)
            }
        }
    }

    /// Inline Markdown, with "- " and "* " list lines shown as bullets: the summary is written as such lists.
    static func markdown(_ text: String) -> AttributedString {
        let text = text.split(separator: "\n", omittingEmptySubsequences: false).map { line in
            for marker in ["- ", "* "] where line.hasPrefix(marker) { return "•  " + line.dropFirst(2) }
            return String(line)
        }.joined(separator: "\n")
        return (try? AttributedString(markdown: text, options: AttributedString.MarkdownParsingOptions(interpretedSyntax: .inlineOnlyPreservingWhitespace))) ?? AttributedString(text)
    }
}

private struct LineRow: View {
    let speaker: Speaker
    let text: String
    let at: Double?

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Text(verbatim: at.map { String(format: "%02d:%02d", Int($0) / 60, Int($0) % 60) } ?? "")
                .font(.caption.monospacedDigit())
                .foregroundStyle(.tertiary)
                .frame(width: 40, alignment: .trailing)
            Text(speaker == .me ? "Me" : "Others")
                .font(.caption.weight(.semibold))
                .foregroundStyle(speaker == .me ? StudioColor.accent : StudioColor.waiting)
                .frame(width: 64, alignment: .leading)
            Text(verbatim: text)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

/// The hints for the call being recorded, newest first.
struct CallHintsView: View {
    let calls: CallRecorder

    var body: some View {
        if !calls.hintsOn {
            Text("Hints are off; turn them on in Calls → Options.").font(.caption).foregroundStyle(.secondary)
        } else if calls.hints.isEmpty {
            HStack(spacing: 6) {
                if calls.hinting { ProgressView().controlSize(.mini) }
                Text("Hints come when the others ask or bring something up.").font(.caption).foregroundStyle(.secondary)
            }
        } else {
            VStack(alignment: .leading, spacing: 8) {
                ForEach(calls.hints.prefix(3)) { hint in
                    Text(MeetingDetail.markdown(hint.text))
                        .font(.callout)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(8)
                        .background(StudioColor.accent.opacity(0.10), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                }
            }
        }
    }
}
