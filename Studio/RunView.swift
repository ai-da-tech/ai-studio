import AgentKit
import CodeEditing
import UniformTypeIdentifiers
import Orchestration
import StudioArt
import SwiftUI

/// A run as the chat shows it, as Claude Code does: each step with the command it ran in full, what it printed and
/// the files it changed, a live clock while it runs, a line saying what the agent is at between steps, then the answer.
struct RunView: View {
    let transcript: RunTranscript
    var added: [AddedMessage] = []

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if !transcript.steps.isEmpty || !transcript.thoughts.isEmpty || transcript.isThinking || !added.isEmpty {
                VStack(alignment: .leading, spacing: 2) {
                    RunHistory(steps: transcript.steps, thoughts: transcript.thoughts, added: added).equatable()
                    if transcript.isThinking {
                        ThinkingRow(thought: transcript.currentThought, restart: transcript.restart, since: transcript.lastActivity)
                    }
                }
            }
            if !transcript.text.isEmpty {
                ChatAnswer(source: transcript.text, finished: transcript.isFinished)
                    .font(.body)
                    .lineSpacing(3)
                    // Measured as placed, as the steps' blocks are.
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}

/// Only regroup the steps when they or the intervening thoughts change. The streamed
/// answer and activity clock can update independently of hundreds of completed steps.
private struct RunHistory: View, Equatable {
    let steps: [RunTranscript.Step]
    let thoughts: [RunTranscript.Thought]
    let added: [AddedMessage]

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            ForEach(entries) { entry in
                switch entry {
                case .step(let step):
                    StepRow(step: step).equatable()
                case .edits(let steps):
                    QuietStepsRow(steps: steps, edits: true).equatable()
                case .quiet(let steps):
                    QuietStepsRow(steps: steps).equatable()
                case .thought(let thought):
                    ThoughtRow(thought: thought).equatable()
                case .message(let message):
                    SentWhileWorking(text: message.shown, caption: message.state == .taken
                                     ? String(localized: "Received by agent")
                                     : String(localized: "Awaiting receipt"),
                                     symbol: message.state == .taken ? "checkmark.circle.fill" : "clock")
                        .padding(.vertical, 6)
                }
            }
        }
    }

    /// A step or a thought, in the order they came.
    enum Entry: Identifiable {
        case step(RunTranscript.Step)
        /// Steps in a row that went well and changed no file, folded into one line.
        case quiet([RunTranscript.Step])
        case edits([RunTranscript.Step])
        case thought(RunTranscript.Thought)
        case message(AddedMessage)

        var id: String {
            switch self {
            case .step(let step): "step-" + step.id
            case .quiet(let steps): "quiet-" + (steps.first?.id ?? "")
            case .edits(let steps): "edits-" + (steps.first?.id ?? "")
            case .thought(let thought): "thought-\(thought.id)"
            case .message(let message): "message-\(message.id)"
            }
        }
    }

    /// A step that needs no look: it went well and changed no file. Failures, denials, steps at work and edits stay
    /// open in the chat; the rest fold (an audit, 2026-12-16: tool calls with their JSON filled the conversation).
    static func isQuiet(_ step: RunTranscript.Step) -> Bool {
        step.state == .done && step.changes.isEmpty
    }

    /// The steps with the thoughts that came between them; one still streaming shows in the thinking line instead.
    var entries: [Entry] {
        let thoughts = Dictionary(grouping: self.thoughts.filter { $0.duration != nil }, by: \.afterSteps)
        let messages = Dictionary(grouping: added) { min($0.afterSteps, steps.count) }
        var entries: [Entry] = []
        var quiet: [RunTranscript.Step] = []
        let recentEdits = Set(steps.lazy.filter { !$0.changes.isEmpty }.suffix(12).map(\.id))
        var edits: [RunTranscript.Step] = []
        func flush() {
            if !edits.isEmpty {
                entries.append(.edits(edits))
                edits = []
            }
            if quiet.count > 1 { entries.append(.quiet(quiet)) } else { entries += quiet.map(Entry.step) }
            quiet = []
        }
        for index in 0...steps.count {
            let between = thoughts[index] ?? []
            let sent = messages[index] ?? []
            if !between.isEmpty || !sent.isEmpty { flush() }
            var remaining = between[...]
            for message in sent {
                while let thought = remaining.first, thought.id < message.afterThoughts {
                    entries.append(.thought(thought))
                    remaining.removeFirst()
                }
                entries.append(.message(message))
            }
            entries += remaining.map(Entry.thought)
            guard index < steps.count else { break }
            let step = steps[index]
            if Self.isQuiet(step) {
                if !edits.isEmpty { flush() }
                quiet.append(step)
            } else if step.state == .done, !step.changes.isEmpty, !recentEdits.contains(step.id) {
                if !quiet.isEmpty || edits.count >= 12 { flush() }
                edits.append(step)
            } else {
                flush()
                entries.append(.step(step))
            }
        }
        flush()
        return entries
    }
}

extension EnvironmentValues {
    @Entry var answerRoots: [URL] = []
}

extension View {
    func answerLinks(_ text: AttributedString, controls: Bool = true) -> some View {
        modifier(AnswerLinkHandler(text: text, controls: controls))
    }
}

struct AnswerAttachment<Label: View>: View {
    let file: URL
    @ViewBuilder let label: () -> Label

    var body: some View {
        HStack {
            Link(destination: file, label: label)
            Button { NSWorkspace.shared.activateFileViewerSelecting([file]) } label: {
                Image(systemName: "folder")
            }.help("Show in Finder").accessibilityLabel("Show in Finder")
        }.modifier(AnswerLinkHandler(text: AttributedString(), controls: false))
    }
}

private struct AnswerLinkHandler: ViewModifier {
    let text: AttributedString
    var controls = true
    var blocks: [AnswerText.Block] = []
    @AppStorage(ExternalEditor.key) private var editor = ""
    @State private var editing: URL?
    @State private var line: Int?
    @Environment(\.answerRoots) private var roots
    @State private var choices: [URL] = []
    @State private var reveal = false
    @State private var problem: String?

    private func show(_ file: URL, inFinder: Bool) {
        if inFinder || file.pathExtension.lowercased() == "apk" {
            NSWorkspace.shared.activateFileViewerSelecting([file])
            return
        }
        let target = file.resolvingSymlinksInPath()
        let values = try? target.resourceValues(forKeys: [.isRegularFileKey, .isExecutableKey, .contentTypeKey])
        if values?.isRegularFile == true, values?.isExecutable == false,
           let type = values?.contentType, !type.conforms(to: .executable) {
            if type.conforms(to: .text) || type.conforms(to: .sourceCode) || type.conforms(to: .json)
                || type.conforms(to: .xml) || type.isDynamic || type == .data || type.conforms(to: .yaml) {
                if editor.isEmpty {
                    editing = target
                } else if editor == ExternalEditor.system {
                    if !NSWorkspace.shared.open(target) { problem = file.path }
                } else if let app = ExternalEditor.app(editor) {
                    let location = EditorTarget(path: target.path, line: line, environment: .local)
                    Task { problem = await ExternalEditor.open(location, in: app) }
                } else {
                    problem = String(localized: "Selected editor unavailable") + "\n" + editor
                }
            } else if !NSWorkspace.shared.open(target) { problem = file.path }
        } else {
            NSWorkspace.shared.activateFileViewerSelecting([file])
        }
    }

    private func follow(_ link: URL, inFinder explicitReveal: Bool = false) {
        // Capture the gesture before a project-folder chooser can dismiss the event.
        let inFinder = explicitReveal || NSEvent.modifierFlags.contains(.command)
            || NSApp.currentEvent?.modifierFlags.contains(.command) == true
        line = AnswerLink.line(link)
        switch AnswerLink(link) {
        case .relative(let path):
            let found = AnswerLink.matches(path, roots: roots)
            if let file = found.first, found.count == 1 { show(file, inFinder: inFinder) }
            else if found.isEmpty {
                problem = (roots.isEmpty ? String(localized: "No local project folder") : String(localized: "File not found in the project")) + "\n" + path
            } else { reveal = inFinder; choices = found }
        case .document(let url):
            guard FileManager.default.fileExists(atPath: url.path) else { problem = url.path; return }
            show(url, inFinder: inFinder)
        default: problem = link.absoluteString
        }
    }

    @ViewBuilder private func linked(_ content: Content) -> some View {
        content.environment(\.openURL, OpenURLAction { link in
            if AnswerLink(link) == .external { return .systemAction }
            follow(link)
            return .handled
        })
        if controls {
            let links = Set(blocks.isEmpty ? text.runs.compactMap(\.link) : blocks.flatMap(\.links))
                .filter { AnswerLink($0) != .external }
            ForEach(links.sorted(by: { $0.absoluteString < $1.absoluteString }), id: \.self) { link in
                HStack {
                    Button { follow(link) } label: {
                        Label(link.lastPathComponent, systemImage: "doc").lineLimit(1).truncationMode(.middle)
                    }.help("Open")
                    Button("Show in Finder", systemImage: "folder") { follow(link, inFinder: true) }
                }.controlSize(.small).help(link.path(percentEncoded: false))
            }
        }
    }

    func body(content: Content) -> some View {
        VStack(alignment: .leading, spacing: 4) { linked(content) }
        .sheet(isPresented: Binding(get: { editing != nil }, set: { if !$0 { editing = nil } })) {
            if let editing {
                SingleFileEditor(url: editing, line: line, close: { self.editing = nil }) {
                    NSWorkspace.shared.activateFileViewerSelecting([editing])
                }.frame(minWidth: 720, minHeight: 480)
            }
        }
        .confirmationDialog("Choose a file", isPresented: Binding(get: { !choices.isEmpty }, set: { if !$0 { choices = [] } })) {
            ForEach(choices, id: \.self) { file in
                Button(file.path) { show(file, inFinder: reveal) }
            }
        }
        .alert("Could not open the file", isPresented: Binding(get: { problem != nil }, set: { if !$0 { problem = nil } })) {
            Button("OK") { problem = nil }
        } message: { Text(verbatim: problem ?? "") }
    }
}

/// Keep one text view for selection. A slow parser can skip intermediate snapshots,
/// but it must always publish progress and process the latest complete source.
struct ChatAnswer: View {
    let source: String
    let finished: Bool
    @State private var blocks: [AnswerText.Block] = []
    @State private var input: AsyncStream<String>.Continuation?

    var body: some View {
        let tail = blocks.last?.text ?? AttributedString()
        SelectableAnswer(text: tail, streaming: !finished, completed: blocks.dropLast())
            .modifier(AnswerLinkHandler(text: tail, controls: finished, blocks: blocks))
            .onChange(of: source) { _, value in input?.yield(value) }
            .task {
                let pipe = AsyncStream<String>.makeStream(bufferingPolicy: .bufferingNewest(1))
                input = pipe.continuation
                defer { pipe.continuation.finish() }
                let renderer = AnswerText.Stream()
                pipe.continuation.yield(source)
                for await value in pipe.stream {
                    let result = await renderer.blocks(value)
                    guard !Task.isCancelled else { return }
                    blocks = result
                }
            }
    }
}

/// A saved reply can reopen with its final height without replaying the streaming parser.
struct SavedLongAnswer: View {
    private static let cache: NSCache<NSString, NSArray> = {
        let cache = NSCache<NSString, NSArray>()
        cache.countLimit = 64
        cache.totalCostLimit = 512 * 1024
        return cache
    }()

    let source: String
    @State private var blocks: [AnswerText.Block]?

    init(source: String) {
        self.source = source
        _blocks = State(initialValue: Self.cache.object(forKey: source as NSString) as? [AnswerText.Block])
    }

    var body: some View {
        let parts = blocks ?? []
        let tail = parts.last?.text ?? AttributedString()
        SelectableAnswer(text: tail, completed: parts.dropLast())
            .modifier(AnswerLinkHandler(text: tail, controls: true, blocks: parts))
            .task {
                guard blocks == nil else { return }
                let result = await AnswerText.Stream().blocks(source)
                guard !Task.isCancelled else { return }
                let cost = source.utf8.count
                if cost <= Self.cache.totalCostLimit {
                    Self.cache.setObject(result as NSArray, forKey: source as NSString, cost: cost)
                }
                blocks = result
            }
    }
}

/// Steps that went well, as one line — how many, which tools, how long — opened to each step's own row.
private struct QuietStepsRow: View, Equatable {
    nonisolated static func == (lhs: Self, rhs: Self) -> Bool { lhs.steps == rhs.steps && lhs.edits == rhs.edits }

    let steps: [RunTranscript.Step]
    var edits = false
    @State private var isOpen = false

    private var tools: String {
        if edits {
            return steps.flatMap(\.changes).map { ($0.path as NSString).lastPathComponent }.joined(separator: ", ")
        }
        var seen: [String] = []
        for step in steps where !seen.contains(step.tool) { seen.append(step.tool) }
        return seen.prefix(4).joined(separator: ", ") + (seen.count > 4 ? "…" : "")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Button {
                withAnimation(.snappy) { isOpen.toggle() }
            } label: {
                HStack(spacing: 8) {
                    Image(systemName: "checkmark")
                        .foregroundStyle(StudioColor.success)
                        .frame(width: 16)
                    Group {
                        if edits { Text("\(steps.count) earlier edits") }
                        else { Text("\(steps.count) steps") }
                    }.fontWeight(.medium)
                    Text(verbatim: tools)
                        .foregroundStyle(.secondary)
                        .truncationMode(.tail)
                    Spacer(minLength: 8)
                    let total = steps.compactMap(\.duration).reduce(0, +)
                    if total > 0 {
                        Text(Duration.seconds(total), format: .units(allowed: [.seconds], width: .narrow, fractionalPart: .show(length: 1)))
                            .foregroundStyle(.secondary)
                    }
                    Image(systemName: "chevron.right")
                        .rotationEffect(.degrees(isOpen ? 90 : 0))
                        .foregroundStyle(.tertiary)
                        .frame(width: 10)
                }
                .font(.code(-2))
                .lineLimit(1)
                .frame(height: 20)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(isOpen ? "Hide the steps" : "Show each step")
            if isOpen {
                ForEach(steps) { step in StepRow(step: step).equatable() }
                    .padding(.leading, 12)
            }
        }
        .padding(.vertical, 3)
    }
}

/// One tool call: its line, and under it the input in full, the files it changed and its output —
/// the output live while it runs, the last lines of a failure, the rest a click away.
private struct StepRow: View, Equatable {
    nonisolated static func == (lhs: Self, rhs: Self) -> Bool { lhs.step == rhs.step }

    let step: RunTranscript.Step
    @State private var isOpen = false

    /// The subject already is the input, as a command is: said once, in the input block.
    private var subjectIsInput: Bool { step.input == step.subject }

    private var outputLines: [Substring] {
        step.output.split(separator: "\n", omittingEmptySubsequences: false).reversed().drop { $0.isEmpty }.reversed()
    }

    /// Output worth showing: an edit's is only the tool telling the model it went well.
    private var hasOutput: Bool {
        !step.output.isEmpty && (step.changes.isEmpty || step.state == .failed)
    }

    private var hasInput: Bool { !(step.input ?? "").isEmpty }

    // A streaming command stays one row high. Removing a growing output block on success
    // would move the entire conversation backwards while the scroll view follows its end.
    private var showsInput: Bool { hasInput && (isOpen || (step.state != .done && step.state != .running)) }

    private var liveTail: Substring? {
        guard step.state == .running, !isOpen, hasOutput else { return nil }
        return step.output.suffix(300).split(whereSeparator: \.isNewline).last
    }

    var body: some View {
        let diffs = step.changes.map(StepDiff.init)
        let canOpen = hasOutput || (hasInput && (step.state == .done || step.state == .running)) ||
            diffs.contains { $0.lines.count > DiffBlock.shortLines }
        VStack(alignment: .leading, spacing: 4) {
            header(diffs, canOpen: canOpen)
            VStack(alignment: .leading, spacing: 4) {
                if showsInput, let input = step.input {
                    CodeBlock(label: "IN", text: input, lineLimit: isOpen ? nil : 8)
                }
                ForEach(diffs.enumerated(), id: \.offset) { _, diff in
                    // One file that the step's line already names needs no heading of its own.
                    DiffBlock(diff: diff, isOpen: isOpen, titled: diffs.count > 1 || step.subject.isEmpty || !diff.change.path.hasSuffix(step.subject))
                }
                if let shown = shownOutput {
                    CodeBlock(label: "OUT", text: shown, lineLimit: nil, tint: step.state == .failed ? StudioColor.failure : nil)
                }
            }
            .padding(.leading, 24)
        }
        .padding(.vertical, 3)
    }

    private func header(_ diffs: [StepDiff], canOpen: Bool) -> some View {
        Button {
            if canOpen { withAnimation(.snappy) { isOpen.toggle() } }
        } label: {
            HStack(spacing: 8) {
                mark
                    .frame(width: 16)
                Text(verbatim: step.tool)
                    .foregroundStyle(StudioColor.identifier)
                    .fontWeight(.medium)
                if step.isPreparing {
                    // The model still writes the call: how much of its input has come, a whole file growing.
                    Group {
                        if step.inputSoFar > 0 {
                            Text("writing its input… \(step.inputSoFar.formatted(.byteCount(style: .file)))")
                        } else {
                            Text("writing its input…")
                        }
                    }
                    .foregroundStyle(.secondary)
                } else if !step.subject.isEmpty, !subjectIsInput || !showsInput {
                    // A command is its input: on the line while its block is folded.
                    Text(verbatim: step.subject.split(separator: "\n").first.map(String.init) ?? step.subject)
                        .foregroundStyle(.secondary)
                        .truncationMode(.middle)
                }
                if let liveTail {
                    Text(verbatim: "› " + liveTail)
                        .foregroundStyle(.secondary)
                        .truncationMode(.head)
                }
                Spacer(minLength: 8)
                summary(diffs)
                    .foregroundStyle(.secondary)
                clock
                    .foregroundStyle(.secondary)
                if canOpen {
                    Image(systemName: "chevron.right")
                        .rotationEffect(.degrees(isOpen ? 90 : 0))
                        .foregroundStyle(.tertiary)
                        .frame(width: 10)
                }
            }
            .font(.code(-2))
            .lineLimit(1)
            .frame(height: 20)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .combine)
    }

    /// An expanded step shows the saved output. Failures always show the last lines.
    private var shownOutput: String? {
        guard hasOutput else { return nil }
        if isOpen { return outputLines.joined(separator: "\n") }
        guard step.state == .failed else { return nil }
        let lines = outputLines
        let tail = lines.suffix(6)
        return (lines.count > tail.count ? "…\n" : "") + tail.joined(separator: "\n")
    }

    @ViewBuilder private func summary(_ diffs: [StepDiff]) -> some View {
        if !diffs.isEmpty {
            let counts = diffs.reduce(into: (0, 0)) { total, diff in
                let lines = diff.counts
                total.0 += lines.added
                total.1 += lines.removed
            }
            HStack(spacing: 4) {
                Text(verbatim: "+\(counts.0)").foregroundStyle(StudioColor.success)
                Text(verbatim: "−\(counts.1)").foregroundStyle(StudioColor.failure)
            }
        } else if hasOutput, !isOpen, step.state != .running {
            Text("\(outputLines.count) lines")
        }
    }

    /// The time it took, or, while it runs, how long it has run so far.
    @ViewBuilder private var clock: some View {
        if let duration = step.duration {
            Text(Duration.seconds(duration), format: .units(allowed: [.seconds], width: .narrow, fractionalPart: .show(length: 1)))
        } else if step.state == .running {
            TimelineView(.periodic(from: step.startedAt, by: 1)) { context in
                Text(Duration.seconds(max(context.date.timeIntervalSince(step.startedAt), 0).rounded(.down)),
                     format: .units(allowed: [.minutes, .seconds], width: .narrow))
            }
        }
    }

    @ViewBuilder private var mark: some View {
        switch step.state {
        case .running: ProgressView().controlSize(.mini)
        case .done: Image(systemName: "checkmark").foregroundStyle(StudioColor.success)
        case .failed: Image(systemName: "xmark").foregroundStyle(StudioColor.failure)
        case .denied: Image(systemName: "hand.raised").foregroundStyle(StudioColor.waiting)
        case .stopped: Image(systemName: "stop.circle").foregroundStyle(.secondary)
        }
    }
}

/// Monospaced text in a quiet box with its label in the gutter, as a terminal's IN and OUT.
private struct CodeBlock: View {
    let label: LocalizedStringKey
    let text: String
    let lineLimit: Int?
    var tint: Color?

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(label)
                .font(.code(-2.5).weight(.semibold))
                .foregroundStyle(.tertiary)
                .frame(width: 26, alignment: .leading)
            Text(verbatim: text)
                .font(.code(-2))
                .foregroundStyle(tint.map { AnyShapeStyle($0) } ?? AnyShapeStyle(.primary))
                .lineLimit(lineLimit)
                .textSelection(.enabled)
                // Its height for the width it gets, measured and placed alike: without it a step's input was
                // measured on two lines and drawn on one, and a turn of many steps ended in empty space under the
                // answer — 13 points a step, 250 under nineteen.
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 5)
        .background(StudioColor.track.opacity(0.35), in: .rect(cornerRadius: 6))
    }
}

/// A file's change as removed and added lines, its first lines only until the step is opened.
private struct StepDiff {
    let change: FileChange
    let lines: [FileChange.Line]
    let counts: (added: Int, removed: Int)

    init(_ change: FileChange) {
        self.change = change
        lines = change.lines
        counts = lines.reduce(into: (added: 0, removed: 0)) { result, line in
            if line.kind == .added { result.added += 1 }
            if line.kind == .removed { result.removed += 1 }
        }
    }
}

private struct DiffBlock: View {
    static let shortLines = 12
    let diff: StepDiff
    private var change: FileChange { diff.change }
    let isOpen: Bool
    var titled = true

    var body: some View {
        let lines = diff.lines
        let shown = lines.prefix(isOpen ? 600 : Self.shortLines)
        VStack(alignment: .leading, spacing: 0) {
            if titled { heading(diff.counts) } else { Color.clear.frame(height: 4) }
            ForEach(shown.enumerated(), id: \.offset) { _, line in
                Text(verbatim: Self.sign(line.kind) + " " + line.text)
                    .font(.code(-2))
                    .foregroundStyle(line.kind == .same ? AnyShapeStyle(.secondary) : AnyShapeStyle(.primary))
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 8)
                    .background(Self.fill(line.kind))
            }
            if lines.count > shown.count {
                Text("\(lines.count - shown.count) more lines")
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
            }
            Color.clear.frame(height: 4)
        }
        .textSelection(.enabled)
        .background(StudioColor.track.opacity(0.35), in: .rect(cornerRadius: 6))
        .clipShape(.rect(cornerRadius: 6))
    }

    private func heading(_ counts: (added: Int, removed: Int)) -> some View {
        HStack(spacing: 6) {
            Image(systemName: change.oldText == nil ? "doc.badge.plus" : "pencil")
                .foregroundStyle(.secondary)
            Text(verbatim: change.path)
                .foregroundStyle(.secondary)
                .truncationMode(.head)
                .lineLimit(1)
            Spacer(minLength: 6)
            Text(verbatim: "+\(counts.added)").foregroundStyle(StudioColor.success)
            Text(verbatim: "−\(counts.removed)").foregroundStyle(StudioColor.failure)
        }
        .font(.code(-2))
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
    }

    private static func sign(_ kind: FileChange.Line.Kind) -> String {
        switch kind {
        case .same: " "
        case .added: "+"
        case .removed: "−"
        }
    }

    private static func fill(_ kind: FileChange.Line.Kind) -> Color {
        switch kind {
        case .same: .clear
        case .added: StudioColor.success.opacity(0.14)
        case .removed: StudioColor.failure.opacity(0.14)
        }
    }
}

/// What the agent thought between steps, folded to how long, opened with a click — or the words it said on its way.
private struct ThoughtRow: View, Equatable {
    nonisolated static func == (lhs: Self, rhs: Self) -> Bool { lhs.thought == rhs.thought }

    let thought: RunTranscript.Thought
    @State private var isOpen = false

    var body: some View {
        switch thought.kind {
        case .thinking: thinking
        case .note: note
        }
    }

    private var thinking: some View {
        VStack(alignment: .leading, spacing: 4) {
            Button {
                withAnimation(.snappy) { isOpen.toggle() }
            } label: {
                HStack(spacing: 8) {
                    Image(systemName: "sparkle")
                        .foregroundStyle(.tertiary)
                        .frame(width: 16)
                    Text("Thought for \(Duration.seconds(max((thought.duration ?? 0).rounded(), 1)).formatted(.units(allowed: [.minutes, .seconds], width: .narrow)))")
                        .foregroundStyle(.secondary)
                    Image(systemName: "chevron.right")
                        .rotationEffect(.degrees(isOpen ? 90 : 0))
                        .foregroundStyle(.tertiary)
                        .frame(width: 10)
                    Spacer(minLength: 0)
                }
                .font(.code(-2))
                .lineLimit(1)
                .frame(height: 20)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(isOpen ? Text("Hide the thinking") : Text("Show what the agent thought"))
            if isOpen {
                Text(verbatim: thought.text.trimmingCharacters(in: .whitespacesAndNewlines))
                    .font(.callout)
                    .italic()
                    .foregroundStyle(.secondary)
                    .lineSpacing(2)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.leading, 24)
                    .transition(.opacity)
            }
        }
        .padding(.vertical, 3)
    }

    private var note: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Image(systemName: "circle.fill")
                .font(.system(size: 5))
                .foregroundStyle(.tertiary)
                .frame(width: 16)
            Text(AnswerText.attributed(thought.text))
                .font(.callout)
                .foregroundStyle(.secondary)
                .lineSpacing(2)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.vertical, 4)
    }
}

extension ThinkingRow {
    /// What happened and what AI Studio does about it: the provider's words, the next try and how soon.
    @ViewBuilder
    func restartLine(_ reason: RestartReason, quiet: TimeInterval) -> some View {
        switch reason {
        case .failed(let message, let attempt, let of, let after):
            let left = max(Int((after - quiet).rounded(.up)), 0)
            if left > 0 {
                Text("\(message) — trying again in \(left)s (\(attempt) of \(of))")
            } else {
                Text("\(message) — trying again (\(attempt) of \(of))")
            }
        case .fallback(let model):
            Text("Switching to backup model \(model)")
        case .outputLimit(let tokens):
            Text("Ran out of room mid-step — asking again with \(tokens.formatted()) tokens")
        case .verification:
            Text("Checking the result against the request")
        case .contextFull:
            Text("The conversation outgrew the context — old tool results cleared, asking again")
        }
    }
}

/// Between steps: what the agent is thinking, or that it works out the next step, with how long since it last did
/// anything — so a long think never looks like a hang, and a real silence says so.
private struct ThinkingRow: View {
    let thought: String?
    /// Why the turn is asked again, said in place of the thought until the new try answers.
    let restart: RestartReason?
    let since: Date?

    var body: some View {
        // Counted from the last activity, not from this redraw: a new answer's word redrew it and restarted the count.
        TimelineView(.periodic(from: since ?? .distantPast, by: 1)) { context in
            let quiet = since.map { max(context.date.timeIntervalSince($0), 0) } ?? 0
            HStack(spacing: 8) {
                HaloMark(isThinking: true)
                    .frame(width: 14, height: 14)
                    .frame(width: 16)
                Text("thinking")
                    .foregroundStyle(StudioColor.identifier)
                    .fontWeight(.medium)
                if let restart {
                    restartLine(restart, quiet: quiet)
                        .foregroundStyle(StudioColor.waiting)
                        .truncationMode(.tail)
                } else if let thought {
                    Text(verbatim: thought)
                        .foregroundStyle(.secondary)
                        .truncationMode(.head)
                } else {
                    Text("working out the next step…")
                        .foregroundStyle(.secondary)
                }
                Spacer(minLength: 8)
                if quiet >= 3 {
                    Text(Duration.seconds(quiet.rounded(.down)), format: .units(allowed: [.minutes, .seconds], width: .narrow))
                        .foregroundStyle(quiet >= 60 ? AnyShapeStyle(StudioColor.waiting) : AnyShapeStyle(.tertiary))
                        .help(quiet >= 60 ? Text("Nothing has come from the agent for a while. Stop ends the turn.") : Text("Since the agent last did something."))
                }
            }
            .font(.code(-2))
            .lineLimit(1)
            .frame(height: 20)
        }
    }
}

#if DEBUG
extension RunTranscript {
    /// A run caught mid-answer, for previews.
    static var preview: RunTranscript {
        var transcript = RunTranscript()
        let start = Date.now
        let calls = [
            (ToolCall(id: "1", name: "xcodebuild", arguments: .object(["command": .string("build -scheme AI Studio")])), 8.0, false),
            (ToolCall(id: "2", name: "read_file", arguments: .object(["path": .string("Sources/AgentKit/AgentRuntime.swift")])), 0.1, false),
            (ToolCall(id: "3", name: "git.log", arguments: .object(["command": .string("-n 5 --oneline")])), 0.2, false)
        ]
        var clock = start
        transcript.apply(.text(""), at: clock)
        transcript.apply(.thinking("The user says the build fails. Building first shows where, then the file."), at: clock + 1)
        clock += 4
        transcript.apply(.text("Building to see where it fails."), at: clock)
        for (call, seconds, failed) in calls {
            transcript.apply(.toolStarted(call), at: clock)
            clock += seconds
            transcript.apply(.toolFinished(call, ToolResult("", isError: failed)), at: clock)
        }
        let edit = ToolCall(id: "4", name: "edit_file", arguments: .object([
            "path": .string("Sources/AgentKit/AgentRuntime.swift"),
            "old_text": .string("func run() {\n    let x = 1\n}"),
            "new_text": .string("func run() async {\n    let x = 2\n}"),
        ]))
        transcript.apply(.toolStarted(edit), at: clock)
        transcript.apply(.toolFinished(edit, ToolResult("Edited.")), at: clock + 0.1)
        let shell = ToolCall(id: "5", name: "shell", arguments: .object(["command": .string("swift test --filter AgentRuntimeTests 2>&1 | tail -20")]))
        transcript.apply(.toolStarted(shell), at: .now - 7)
        transcript.detail("5", output: "Building for debugging...\n[1/12] Compiling AgentKit\n[2/12] Compiling AgentRuntime.swift")
        transcript.apply(.text("""
        **What fails.** The build stops at `AgentRuntime.swift:57`:
        - the closure captures `self` from another actor;
        - `run()` is now `async`, so its callers need `await`.
          - two of them are in tests.

        **What I'll change.** Mark the closure `@Sendable` and await `run()` in its callers
        """))
        return transcript
    }
}

#Preview("Run") {
    RunView(transcript: .preview)
        .padding(18)
        .frame(width: 680)
}
#endif

/// An agent's answer as written in Markdown: bold, italics, code and links drawn, headings in bold, list items with
/// bullets, the lines kept as they came — a model answering in Markdown shouldn't show its asterisks and dashes.
/// A blank line between paragraphs is a small gap rather than a whole empty line.
enum AnswerText {
    /// Completed blocks retain their identity across chunks. Only the unfinished tail is replaced.
    final class Block: Sendable {
        let text: AttributedString
        let links: [URL]
        init(_ text: AttributedString) {
            self.text = text
            links = text.runs.compactMap(\.link)
        }
    }

    /// Reuse only complete lines. The final line may still acquire Markdown delimiters.
    private struct Lines {
        var blocks: [Block] = []
        var count = 0
        var result = AttributedString()
        var inCode = false
        var first = true
        var gapWanted = false
    }

    private final class Rendered {
        let value: AttributedString
        init(_ value: AttributedString) { self.value = value }
    }

    /// Bound both entry count and source bytes. NSCache can evict under memory pressure
    /// without flushing every visible answer when a single new entry arrives.
    @MainActor private static let finishedKept: NSCache<NSString, Rendered> = {
        let cache = NSCache<NSString, Rendered>()
        cache.countLimit = 400
        cache.totalCostLimit = 4 * 1024 * 1024
        return cache
    }()

    @MainActor static func finished(_ text: String) -> AttributedString {
        let key = text as NSString
        if let found = finishedKept.object(forKey: key) { return found.value }
        let drawn = attributed(text)
        let cost = text.utf8.count
        if cost <= finishedKept.totalCostLimit {
            finishedKept.setObject(Rendered(drawn), forKey: key, cost: cost)
        }
        return drawn
    }

    /// Parallel agent replies must not invalidate one another's parsed paragraphs.
    actor Stream {
        fileprivate var prefix = ""
        private var parsed = Lines()

        fileprivate func reset() {
            parsed = Lines()
            prefix = ""
        }

        /// Compare the rendered UTF-8 bytes in bulk. String equality also accepts different
        /// Unicode encodings, which would make the cached byte offset unsafe to reuse.
        fileprivate func matches(_ text: Substring) -> Bool {
            let count = prefix.utf8.count
            guard count > 0 else { return true }
            guard text.utf8.count >= count else { return false }
            let match = text.utf8.withContiguousStorageIfAvailable { bytes in
                prefix.utf8.withContiguousStorageIfAvailable { saved in
                    memcmp(bytes.baseAddress!, saved.baseAddress!, count) == 0
                }
            }
            return match.flatMap { $0 } ?? text.utf8.starts(with: prefix.utf8)
        }

        /// Reuse parsed paragraphs as the last lines change.
        func blocks(_ text: String) -> [Block] {
            guard let newline = text.lastIndex(of: "\n") else { return [Block(attributed(text))] }
            let split = text.index(after: newline)
            let head = text[..<split]
            if !matches(head) {
                reset()
            }
            if head.utf8.count > prefix.utf8.count {
                let start = text.utf8.index(text.startIndex, offsetBy: prefix.utf8.count)
                append(String(text[start..<newline]), to: &parsed, splitBlocks: true)
                prefix = String(head)
            }
            var copy = parsed
            append(String(text[split...]), to: &copy, splitBlocks: true)
            return copy.blocks + [Block(copy.result)]
        }
    }

    static func attributed(_ text: String) -> AttributedString {
        var lines = Lines()
        append(text, to: &lines)
        return lines.result
    }

    private static func append(_ text: String, to lines: inout Lines, splitBlocks: Bool = false) {
        for line in text.components(separatedBy: "\n") {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("```") {
                lines.inCode.toggle()
                continue
            }
            if !lines.inCode, trimmed.isEmpty {
                // Blank lines run together into one gap, and none at the start or the end.
                lines.gapWanted = !lines.first
                continue
            }
            if !lines.first {
                if splitBlocks && lines.count >= 16 {
                    lines.blocks.append(Block(lines.result))
                    lines.result = AttributedString()
                    lines.count = 0
                } else {
                    lines.result += AttributedString("\n")
                }
                if lines.gapWanted { lines.result += gap }
            }
            lines.count += 1
            lines.first = false
            lines.gapWanted = false
            if lines.inCode {
                var code = AttributedString(line)
                code.font = .code()
                lines.result += AnswerLink.linkingPaths(code)
                continue
            }
            if let heading = trimmed.firstMatch(of: /^#{1,6}\s+(.*)$/) {
                var part = inline(String(heading.1))
                part.font = .body.bold()
                lines.result += part
                continue
            }
            if trimmed.firstMatch(of: /^([-*_])(\s*\1){2,}$/) != nil {
                var rule = AttributedString(String(repeating: "─", count: 24))
                rule.foregroundColor = .secondary
                lines.result += rule
                continue
            }
            if let item = line.firstMatch(of: /^(\s*)[-*+]\s+(.*)$/) {
                // Two spaces of the source a level, each level indented by a bullet's width.
                let level = item.1.count / 2
                lines.result += AttributedString(String(repeating: "\u{2003}", count: level) + (level == 0 ? "•\u{2002}" : "◦\u{2002}"))
                lines.result += inline(String(item.2))
                continue
            }
            lines.result += inline(line)
        }
    }

    /// The gap a blank line leaves: an empty line in a small font.
    private static var gap: AttributedString {
        var gap = AttributedString("\n")
        gap.font = .system(size: 5)
        return gap
    }

    private static func inline(_ line: String) -> AttributedString {
        let parsed = (try? AttributedString(markdown: line, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace))) ?? AttributedString(line)
        return AnswerLink.linkingPaths(parsed)
    }
}
