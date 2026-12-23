import Foundation

/// What a run has done so far, folded from its `AgentEvent`s for display:
/// one step per tool call with its outcome and time, and the answer text.
public struct RunTranscript: Sendable, Equatable {
    public enum StepState: Sendable, Equatable {
        case running
        case done
        case failed
        case denied
        /// Still going when the turn ended — stopped, or the agent never said how it went.
        case stopped
    }

    public struct Step: Sendable, Equatable, Identifiable {
        /// The tool call's id.
        public let id: String
        public let tool: String
        /// The argument that best says what the call is about, such as a path or a command.
        public var subject: String
        public var state: StepState
        public let startedAt: Date
        public var duration: TimeInterval?
        /// What the call was given, in full: the command line, or the arguments that aren't the subject.
        public var input: String?
        /// What it printed or returned, its tail at most `outputLimit` characters; filled as it runs.
        public var output = ""
        /// Files it wrote or edited, with their text before and after.
        public var changes: [FileChange] = []
        /// The model is still writing the call: how much of its input has come.
        public var isPreparing = false
        public var inputSoFar = 0
    }

    /// What the agent thought, or said on its way, between steps — kept where it came, as Claude Code shows it.
    public struct Thought: Sendable, Equatable, Identifiable {
        public enum Kind: Sendable, Equatable {
            /// The model's own thinking (Claude's thinking, a reasoning model's reasoning, an agent's thoughts).
            case thinking
            /// What it wrote before calling a tool: its words on the way, not the answer.
            case note
        }

        public let id: Int
        public let kind: Kind
        /// The steps before it: it shows after them, before the next.
        public let afterSteps: Int
        public internal(set) var text: String
        public let startedAt: Date
        /// How long it went on; nil while it still streams.
        public internal(set) var duration: TimeInterval?
    }

    /// The most of a step's output kept: its end, where the outcome is.
    public static let outputLimit = 20_000
    /// The most of one thought kept: its beginning, where the reasoning starts.
    public static let thoughtLimit = 40_000


    public private(set) var steps: [Step] = []
    /// Its thinking and the words it said on its way, in order, each placed after the steps before it.
    public private(set) var thoughts: [Thought] = []
    public private(set) var text = ""
    public private(set) var isFinished = false
    /// The model declined to go on.
    public private(set) var isRefused = false
    /// The conversation's earlier turns were summed up before this run.
    public private(set) var isCompacted = false
    /// The run paused after this many steps, its work kept.
    public private(set) var pausedAfter: Int?
    /// When anything last came — text, a step, its output: the clock of "working for…".
    public private(set) var lastActivity: Date?
    /// Why the model turn is being asked again, until something of the new try comes.
    public private(set) var restart: RestartReason?
    /// The thoughts before the model turn under way: a restart takes back the ones after.
    private var turnMark = 0

    public init() {}

    /// Replace a delivery marker with the verified local report, preserving tool steps and their timing.
    public mutating func setFinalAnswer(_ answer: String) {
        text = answer
    }

    /// True while the agent works and has not answered yet: no tool runs and no text has come.
    public var isThinking: Bool {
        !isFinished && text.isEmpty && !steps.contains { $0.state == .running }
    }

    public mutating func apply(_ event: AgentEvent, at now: Date = .now) {
        switch event {
        case .thinking(let fragment):
            restart = nil
            think(fragment, at: now)
            return
        case .usage, .usageOf, .toolOutput, .restarted, .toolPreparing:
            break
        default:
            endThought(at: now)
        }
        lastActivity = now
        switch event {
        case .restarted, .usage, .usageOf: break
        default: restart = nil
        }
        switch event {
        case .restarted(let reason):
            // What streamed of the dropped try is no longer the answer, nor its thinking.
            restart = reason
            text = ""
            if thoughts.count > turnMark { thoughts.removeSubrange(turnMark...) }
            steps.removeAll(where: \.isPreparing)
        case .text(let fragment):
            text += fragment
        case .thinking, .usage, .usageOf:
            break
        case .toolPreparing(let id, let name, let size):
            if let index = steps.lastIndex(where: { $0.id == id }) {
                steps[index].inputSoFar = size
            } else {
                note(at: now)
                var step = Step(id: id, tool: name, subject: "", state: .running, startedAt: now)
                step.isPreparing = true
                step.inputSoFar = size
                steps.append(step)
            }
        case .toolStarted(let call) where steps.contains(where: { $0.id == call.id && $0.isPreparing }):
            // The call it was writing now runs: the same line, told what it is about.
            let index = steps.lastIndex { $0.id == call.id }!
            steps[index].isPreparing = false
            steps[index].subject = Self.subject(of: call.arguments)
            steps[index].input = Self.input(of: call.arguments, subject: steps[index].subject)
            steps[index].changes = Self.changes(of: call)
            turnMark = thoughts.count
        case .toolStarted(let call):
            // Text before a tool call was the model's words on its way, kept as a note; the answer comes after.
            note(at: now)
            var step = Step(id: call.id, tool: call.name, subject: Self.subject(of: call.arguments), state: .running, startedAt: now)
            step.input = Self.input(of: call.arguments, subject: step.subject)
            step.changes = Self.changes(of: call)
            steps.append(step)
            turnMark = thoughts.count
        case .toolFinished(let call, let result):
            if !result.content.isEmpty, let index = steps.lastIndex(where: { $0.id == call.id }) {
                steps[index].output = Self.tail(result.content)
            }
            finish(call.id, as: result.isError ? .failed : .done, at: now)
            turnMark = thoughts.count
        case .toolOutput(let id, let output):
            if let index = steps.lastIndex(where: { $0.id == id }), steps[index].state == .running {
                steps[index].output = Self.tail(output)
            }
        case .toolDenied(let call):
            if !steps.contains(where: { $0.id == call.id }) {
                steps.append(Step(id: call.id, tool: call.name, subject: Self.subject(of: call.arguments), state: .denied, startedAt: now))
            }
            finish(call.id, as: .denied, at: now)
            turnMark = thoughts.count
        case .refused:
            isRefused = true
        case .finished:
            isFinished = true
            for index in steps.indices where steps[index].state == .running {
                steps[index].state = .stopped
                steps[index].duration = now.timeIntervalSince(steps[index].startedAt)
            }
        case .compacted:
            isCompacted = true
        case .stepLimitReached(let steps):
            pausedAfter = steps
        }
    }

    /// Says better what a step is about, as an external agent does once it knows: the command, the file.
    public mutating func describe(_ id: String, as subject: String) {
        guard !subject.isEmpty, let index = steps.lastIndex(where: { $0.id == id }) else { return }
        steps[index].subject = subject
    }

    /// What an external agent says about a step as it goes: its full input, its output so far, the files it changes.
    public mutating func detail(_ id: String, input: String? = nil, output: String? = nil, changes: [FileChange] = [], at now: Date = .now) {
        guard let index = steps.lastIndex(where: { $0.id == id }) else { return }
        lastActivity = now
        if let input, !input.isEmpty { steps[index].input = input }
        if let output { steps[index].output = Self.tail(output) }
        if !changes.isEmpty { steps[index].changes = changes }
    }

    /// The agent thinking between steps: added to the thought it is in, or begun as a new one — from when it last
    /// did anything, which is when it started thinking.
    public mutating func think(_ fragment: String, at now: Date = .now) {
        defer { lastActivity = now }
        guard !fragment.isEmpty else { return }
        if let last = thoughts.indices.last, thoughts[last].kind == .thinking, thoughts[last].duration == nil {
            let remaining = Self.thoughtLimit - thoughts[last].text.count
            if remaining > 0 { thoughts[last].text += fragment.prefix(remaining) }
        } else {
            thoughts.append(Thought(id: thoughts.count, kind: .thinking, afterSteps: steps.count,
                                    text: String(fragment.prefix(Self.thoughtLimit)), startedAt: lastActivity ?? now))
        }
    }

    /// The thought still streaming, if any.
    public var openThought: Thought? {
        thoughts.last.flatMap { $0.duration == nil ? $0 : nil }
    }

    /// The streaming thought's last sentence or line, short enough for one line.
    public var currentThought: String? {
        guard let thought = openThought?.text else { return nil }
        var tail = thought[...]
        while let last = tail.last, last.isNewline || last.isWhitespace { tail = tail.dropLast() }
        guard !tail.isEmpty else { return nil }
        let start = tail.lastIndex(where: \.isNewline).map { tail.index(after: $0) } ?? tail.startIndex
        let line = tail[start...].drop(while: \.isWhitespace).suffix(161)
        return line.count > 160 ? "…" + line.suffix(159) : String(line)
    }

    /// The streaming thought ended: something else came.
    private mutating func endThought(at now: Date) {
        guard let last = thoughts.indices.last, thoughts[last].duration == nil else { return }
        thoughts[last].duration = max(now.timeIntervalSince(thoughts[last].startedAt), 0)
    }

    /// The text so far kept as a note where it came, the answer starting again after it.
    private mutating func note(at now: Date) {
        let said = text.trimmingCharacters(in: .whitespacesAndNewlines)
        text = ""
        guard !said.isEmpty else { return }
        thoughts.append(Thought(id: thoughts.count, kind: .note, afterSteps: steps.count,
                                text: String(said.prefix(Self.thoughtLimit)), startedAt: now, duration: 0))
    }

    private mutating func finish(_ id: String, as state: StepState, at now: Date) {
        guard let index = steps.lastIndex(where: { $0.id == id }) else { return }
        steps[index].isPreparing = false
        steps[index].state = state
        steps[index].duration = now.timeIntervalSince(steps[index].startedAt)
    }

    static func tail(_ text: String) -> String {
        guard text.utf8.count > outputLimit,
              let start = text.index(text.endIndex, offsetBy: -outputLimit, limitedBy: text.startIndex),
              start != text.startIndex else { return text }
        return "…\n" + text[start...]
    }

    /// Text without the Markdown fence an agent puts around a command's output for the model.
    public static func unfenced(_ text: String) -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix("```"), trimmed.hasSuffix("```"), trimmed.count >= 6,
              let open = trimmed.firstIndex(of: "\n") else { return text }
        let body = trimmed[trimmed.index(after: open)...].dropLast(3)
        return String(body.hasSuffix("\n") ? body.dropLast() : body)
    }

    /// Arguments whose text is a file's content: shown as changes, not input.
    private static let contentKeys: Set<String> = ["content", "old_text", "new_text", "old_string", "new_string", "edits"]

    /// The full input: a command as it is; otherwise each argument but the subject and file contents, one per line.
    public static func input(of arguments: JSONValue, subject: String) -> String? {
        guard case .object(let fields) = arguments else { return nil }
        if case .string(let command)? = fields["command"] { return command }
        let lines = fields.keys.sorted().compactMap { key -> String? in
            guard !contentKeys.contains(key), let value = fields[key] else { return nil }
            let text: String
            switch value {
            case .string(let string): text = string
            case .null, .bool(false): return nil
            default: text = (try? String(decoding: JSONEncoder().encode(value), as: UTF8.self)) ?? ""
            }
            guard !text.isEmpty, text != subject else { return nil }
            return "\(key): \(text.count > 400 ? text.prefix(400) + "…" : text)"
        }
        return lines.isEmpty ? nil : lines.joined(separator: "\n")
    }

    /// The files a call writes or edits, from its arguments, as AI Studio's own tools and Claude Code's name them.
    public static func changes(of call: ToolCall) -> [FileChange] {
        let path = call.arguments["path"]?.stringValue ?? call.arguments["file_path"]?.stringValue
        guard let path else { return [] }
        if let new = call.arguments["new_text"]?.stringValue ?? call.arguments["new_string"]?.stringValue {
            return [FileChange(path: path, oldText: call.arguments["old_text"]?.stringValue ?? call.arguments["old_string"]?.stringValue, newText: new)]
        }
        if let content = call.arguments["content"]?.stringValue {
            return [FileChange(path: path, oldText: nil, newText: content)]
        }
        if let edits = call.arguments["edits"]?.arrayValue {
            return edits.compactMap { edit in
                edit["new_string"]?.stringValue.map { FileChange(path: path, oldText: edit["old_string"]?.stringValue, newText: $0) }
            }
        }
        return []
    }

    /// Keys that usually name what a tool works on, most telling first.
    private static let subjectKeys = ["path", "file_path", "command", "pattern", "query", "url", "name"]

    static func subject(of arguments: JSONValue) -> String {
        guard case .object(let fields) = arguments else { return "" }
        for key in subjectKeys {
            if case .string(let value)? = fields[key] { return value }
        }
        for key in fields.keys.sorted() {
            if case .string(let value)? = fields[key] { return value }
        }
        return ""
    }
}

/// A file a step writes or edits: its text before (none for a whole new file) and after.
public struct FileChange: Sendable, Equatable, Hashable {
    public let path: String
    public let oldText: String?
    public let newText: String
    /// The change as a unified diff, when the agent gives it so rather than as texts (Codex does).
    public let patch: String?

    public init(path: String, oldText: String?, newText: String) {
        self.path = path
        self.oldText = oldText
        self.newText = newText
        patch = nil
    }

    public init(path: String, patch: String) {
        self.path = path
        oldText = ""
        newText = ""
        self.patch = patch
    }

    /// Lines added and removed, as the diff counts them.
    public var lineCounts: (added: Int, removed: Int) {
        let diff = lines.reduce(into: (0, 0)) { counts, line in
            switch line.kind {
            case .added: counts.0 += 1
            case .removed: counts.1 += 1
            case .same: break
            }
        }
        return (diff.0, diff.1)
    }

    public struct Line: Sendable, Equatable, Hashable {
        public enum Kind: Sendable, Equatable, Hashable { case same, added, removed }
        public let kind: Kind
        public let text: String
    }

    /// A line diff of the change: common lines kept, removed then added in between.
    public var lines: [Line] {
        if let patch { return Self.lines(ofPatch: patch) }
        let old = (oldText ?? "").isEmpty ? [] : (oldText ?? "").components(separatedBy: "\n")
        let new = newText.isEmpty ? [] : newText.components(separatedBy: "\n")
        // Too big for the table: everything old goes, everything new comes.
        guard old.count * new.count <= 250_000 else {
            return old.map { Line(kind: .removed, text: $0) } + new.map { Line(kind: .added, text: $0) }
        }
        var lengths = Array(repeating: Array(repeating: 0, count: new.count + 1), count: old.count + 1)
        for i in stride(from: old.count - 1, through: 0, by: -1) {
            for j in stride(from: new.count - 1, through: 0, by: -1) {
                lengths[i][j] = old[i] == new[j] ? lengths[i + 1][j + 1] + 1 : max(lengths[i + 1][j], lengths[i][j + 1])
            }
        }
        var result: [Line] = []
        var i = 0, j = 0
        while i < old.count || j < new.count {
            if i < old.count, j < new.count, old[i] == new[j] {
                result.append(Line(kind: .same, text: old[i])); i += 1; j += 1
            } else if i < old.count, j == new.count || lengths[i + 1][j] >= lengths[i][j + 1] {
                result.append(Line(kind: .removed, text: old[i])); i += 1
            } else {
                result.append(Line(kind: .added, text: new[j])); j += 1
            }
        }
        return result
    }

    /// A unified diff's lines, without its headers and hunk marks.
    static func lines(ofPatch patch: String) -> [Line] {
        patch.components(separatedBy: "\n").compactMap { line in
            if line.hasPrefix("+++") || line.hasPrefix("---") || line.hasPrefix("@@") || line.hasPrefix("diff ") || line.hasPrefix("index ") || line.hasPrefix("\\") {
                return nil
            }
            if line.hasPrefix("+") { return Line(kind: .added, text: String(line.dropFirst())) }
            if line.hasPrefix("-") { return Line(kind: .removed, text: String(line.dropFirst())) }
            if line.hasPrefix(" ") { return Line(kind: .same, text: String(line.dropFirst())) }
            return line.isEmpty ? nil : Line(kind: .same, text: line)
        }
    }
}

extension RunTranscript {
    /// Pending display updates for one turn. Flush before a new tool, restart or other
    /// structural event so partial text stays on the correct side of the event.
    public struct StreamBatch: Sendable {
        private var thought = ""
        private var text = ""
        private var output: [String: String] = [:]
        private var progress: (id: String, size: Int)?
        private var thoughtRoom = RunTranscript.thoughtLimit
        public var hasText: Bool { !text.isEmpty }
        public var isEmpty: Bool { thought.isEmpty && text.isEmpty && output.isEmpty && progress == nil }

        public init() {}

        /// The first preparation event creates the row immediately. Only subsequent
        /// byte counts are replaceable, like snapshots of command output.
        public mutating func enqueue(_ event: AgentEvent, for transcript: RunTranscript) -> Bool {
            switch event {
            case .text(let fragment):
                text += fragment
            case .thinking(let fragment) where !hasText && !fragment.isEmpty:
                if thoughtRoom > 0 {
                    let part = fragment.prefix(thoughtRoom)
                    thought += part
                    thoughtRoom -= part.count
                }
            case .toolOutput(let id, let snapshot):
                output[id] = snapshot
            case .toolPreparing(let id, _, let size) where transcript.steps.last?.id == id && transcript.steps.last?.isPreparing == true:
                progress = (id, size)
            default:
                return false
            }
            return true
        }

        public func apply(to transcript: inout RunTranscript, at now: Date = .now) {
            if let progress, let last = transcript.steps.last, last.id == progress.id, last.isPreparing {
                transcript.apply(.toolPreparing(id: progress.id, name: last.tool, inputSoFar: progress.size), at: now)
            }
            for (id, snapshot) in output {
                transcript.apply(.toolOutput(id: id, text: snapshot), at: now)
            }
            if !thought.isEmpty { transcript.apply(.thinking(thought), at: now) }
            if !text.isEmpty { transcript.apply(.text(text), at: now) }
        }
    }
}
