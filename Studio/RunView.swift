import AgentKit
import StudioArt
import SwiftUI

/// A run as the chat shows it, as Claude Code does: each step with the command it ran in full, what it printed and
/// the files it changed, a live clock while it runs, a line saying what the agent is at between steps, then the answer.
struct RunView: View {
    let transcript: RunTranscript

    var body: some View {
        let entries = self.entries
        VStack(alignment: .leading, spacing: 10) {
            if !entries.isEmpty || transcript.isThinking {
                VStack(alignment: .leading, spacing: 2) {
                    ForEach(entries) { entry in
                        switch entry {
                        case .step(let step):
                            StepRow(step: step).equatable()
                        case .quiet(let steps):
                            QuietStepsRow(steps: steps).equatable()
                        case .thought(let thought):
                            ThoughtRow(thought: thought).equatable()
                        }
                    }
                    if transcript.isThinking {
                        ThinkingRow(thought: transcript.currentThought, restart: transcript.restart, since: transcript.lastActivity)
                    }
                }
            }
            if !transcript.text.isEmpty {
                Text(answer)
                    .font(.body)
                    .lineSpacing(3)
                    .textSelection(.enabled)
                    // Measured as placed, as the steps' blocks are.
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}

extension RunView {
    /// A step or a thought, in the order they came.
    enum Entry: Identifiable {
        case step(RunTranscript.Step)
        /// Steps in a row that went well and changed no file, folded into one line.
        case quiet([RunTranscript.Step])
        case thought(RunTranscript.Thought)

        var id: String {
            switch self {
            case .step(let step): "step-" + step.id
            case .quiet(let steps): "quiet-" + (steps.first?.id ?? "")
            case .thought(let thought): "thought-\(thought.id)"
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
        let thoughts = Dictionary(grouping: transcript.thoughts.filter { $0.duration != nil }, by: \.afterSteps)
        var entries: [Entry] = []
        var quiet: [RunTranscript.Step] = []
        func flush() {
            if quiet.count > 1 { entries.append(.quiet(quiet)) } else { entries += quiet.map(Entry.step) }
            quiet = []
        }
        for index in 0...transcript.steps.count {
            let between = thoughts[index] ?? []
            if !between.isEmpty { flush() }
            entries += between.map(Entry.thought)
            guard index < transcript.steps.count else { break }
            let step = transcript.steps[index]
            if Self.isQuiet(step) { quiet.append(step) } else { flush(); entries.append(.step(step)) }
        }
        flush()
        return entries
    }

    /// The answer with a caret in the accent while it still streams.
    private var answer: AttributedString {
        if transcript.isFinished { return AnswerText.finished(transcript.text) }
        var answer = AnswerText.streaming(transcript.text)
        var caret = AttributedString(" ▍")
        caret.foregroundColor = StudioColor.accent
        answer += caret
        return answer
    }
}

/// Steps that went well, as one line — how many, which tools, how long — opened to each step's own row.
private struct QuietStepsRow: View, Equatable {
    nonisolated static func == (lhs: Self, rhs: Self) -> Bool { lhs.steps == rhs.steps }

    let steps: [RunTranscript.Step]
    @State private var isOpen = false

    private var tools: String {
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
                    Text("\(steps.count) steps")
                        .fontWeight(.medium)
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

    /// The input in full shows while the step runs, when it went wrong, or when opened: a call that went well is
    /// its line (an audit, 2026-12-16: every call's JSON filled the conversation).
    private var showsInput: Bool { hasInput && (isOpen || step.state != .done) }

    private var canOpen: Bool {
        hasOutput || (hasInput && step.state == .done) || step.changes.contains { $0.lines.count > DiffBlock.shortLines }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            header
            VStack(alignment: .leading, spacing: 4) {
                if showsInput, let input = step.input {
                    CodeBlock(label: "IN", text: input, lineLimit: isOpen ? nil : 8)
                }
                ForEach(Array(step.changes.enumerated()), id: \.offset) { _, change in
                    // One file that the step's line already names needs no heading of its own.
                    DiffBlock(change: change, isOpen: isOpen, titled: step.changes.count > 1 || step.subject.isEmpty || !change.path.hasSuffix(step.subject))
                }
                if let shown = shownOutput {
                    CodeBlock(label: "OUT", text: shown, lineLimit: nil, tint: step.state == .failed ? StudioColor.failure : nil)
                }
            }
            .padding(.leading, 24)
        }
        .padding(.vertical, 3)
    }

    private var header: some View {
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
                Spacer(minLength: 8)
                summary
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

    /// What the output shows: in full when open; while it runs, or when it failed, its last lines.
    private var shownOutput: String? {
        guard hasOutput else { return nil }
        if isOpen { return outputLines.joined(separator: "\n") }
        guard step.state == .running || step.state == .failed else { return nil }
        let tail = outputLines.suffix(6)
        return (outputLines.count > tail.count ? "…\n" : "") + tail.joined(separator: "\n")
    }

    @ViewBuilder private var summary: some View {
        if !step.changes.isEmpty {
            let counts = step.changes.reduce(into: (0, 0)) { total, change in
                let lines = change.lineCounts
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
private struct DiffBlock: View {
    static let shortLines = 12
    let change: FileChange
    let isOpen: Bool
    var titled = true

    var body: some View {
        let lines = change.lines
        let counts = change.lineCounts
        let shown = isOpen ? Array(lines.prefix(600)) : Array(lines.prefix(Self.shortLines))
        VStack(alignment: .leading, spacing: 0) {
            if titled { heading(counts) } else { Color.clear.frame(height: 4) }
            ForEach(Array(shown.enumerated()), id: \.offset) { _, line in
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
        case .outputLimit(let tokens):
            Text("Ran out of room mid-step — asking again with \(tokens.formatted()) tokens")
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
    /// Answers drawn lately, up to their last paragraph break: an answer streaming in has only its last paragraph
    /// read again for each word, not the whole of it.
    @MainActor private static var kept: [String: AttributedString] = [:]

    /// Finished answers drawn before: a task's history parsed every answer's Markdown again on each visit and each
    /// redraw, a good part of switching to a long task (the user, 2026-12-14).
    @MainActor private static var finishedKept: [String: AttributedString] = [:]

    /// A finished answer, parsed once.
    @MainActor static func finished(_ text: String) -> AttributedString {
        if let found = finishedKept[text] { return found }
        let drawn = attributed(text)
        if finishedKept.count > 400 { finishedKept.removeAll() }
        finishedKept[text] = drawn
        return drawn
    }

    /// The answer as `attributed` makes it, its finished paragraphs taken from what was made before.
    @MainActor static func streaming(_ text: String) -> AttributedString {
        guard let split = boundary(text) else { return attributed(text) }
        let head = String(text[..<split])
        let drawn: AttributedString
        if let found = kept[head] {
            drawn = found
        } else {
            drawn = attributed(head)
            if kept.count > 8 { kept.removeAll() }
            kept[head] = drawn
        }
        let rest = attributed(String(text[split...]))
        guard !rest.characters.isEmpty else { return drawn }
        // What a blank line between them makes in one piece.
        return drawn + AttributedString("\n") + gap + rest
    }

    /// The last paragraph break outside a code block with text before it, where an answer can be cut in two.
    static func boundary(_ text: String) -> String.Index? {
        guard let found = text.range(of: "\n\n", options: .backwards) else { return nil }
        let head = text[..<found.lowerBound]
        guard head.contains(where: { !$0.isWhitespace }) else { return nil }
        let fences = head.split(separator: "\n", omittingEmptySubsequences: false).filter { $0.trimmingCharacters(in: .whitespaces).hasPrefix("```") }.count
        return fences.isMultiple(of: 2) ? found.lowerBound : nil
    }

    static func attributed(_ text: String) -> AttributedString {
        var result = AttributedString()
        var inCode = false
        var first = true
        var gapWanted = false
        for line in text.components(separatedBy: "\n") {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("```") {
                inCode.toggle()
                continue
            }
            if !inCode, trimmed.isEmpty {
                // Blank lines run together into one gap, and none at the start or the end.
                gapWanted = !first
                continue
            }
            if !first {
                result += AttributedString("\n")
                if gapWanted { result += gap }
            }
            first = false
            gapWanted = false
            if inCode {
                var code = AttributedString(line)
                code.font = .code()
                result += code
                continue
            }
            if let heading = trimmed.firstMatch(of: /^#{1,6}\s+(.*)$/) {
                var part = inline(String(heading.1))
                part.font = .body.bold()
                result += part
                continue
            }
            if trimmed.firstMatch(of: /^([-*_])(\s*\1){2,}$/) != nil {
                var rule = AttributedString(String(repeating: "─", count: 24))
                rule.foregroundColor = .secondary
                result += rule
                continue
            }
            if let item = line.firstMatch(of: /^(\s*)[-*+]\s+(.*)$/) {
                // Two spaces of the source a level, each level indented by a bullet's width.
                let level = item.1.count / 2
                result += AttributedString(String(repeating: "\u{2003}", count: level) + (level == 0 ? "•\u{2002}" : "◦\u{2002}"))
                result += inline(String(item.2))
                continue
            }
            result += inline(line)
        }
        return result
    }

    /// The gap a blank line leaves: an empty line in a small font.
    private static var gap: AttributedString {
        var gap = AttributedString("\n")
        gap.font = .system(size: 5)
        return gap
    }

    private static func inline(_ line: String) -> AttributedString {
        (try? AttributedString(markdown: line, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace))) ?? AttributedString(line)
    }
}
