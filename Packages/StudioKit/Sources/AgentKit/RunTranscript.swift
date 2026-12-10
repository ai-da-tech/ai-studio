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
    }

    public private(set) var steps: [Step] = []
    public private(set) var text = ""
    public private(set) var isFinished = false
    /// The model declined to go on.
    public private(set) var isRefused = false
    /// The conversation's earlier turns were summed up before this run.
    public private(set) var isCompacted = false
    /// The run paused after this many steps, its work kept.
    public private(set) var pausedAfter: Int?

    public init() {}

    /// True while the agent works and has not answered yet: no tool runs and no text has come.
    public var isThinking: Bool {
        !isFinished && text.isEmpty && !steps.contains { $0.state == .running }
    }

    public mutating func apply(_ event: AgentEvent, at now: Date = .now) {
        switch event {
        case .text(let fragment):
            text += fragment
        case .toolStarted(let call):
            // Text before a tool call was the model thinking aloud; the answer comes after.
            text = ""
            steps.append(Step(id: call.id, tool: call.name, subject: Self.subject(of: call.arguments), state: .running, startedAt: now))
        case .toolFinished(let call, let result):
            finish(call.id, as: result.isError ? .failed : .done, at: now)
        case .toolDenied(let call):
            if !steps.contains(where: { $0.id == call.id }) {
                steps.append(Step(id: call.id, tool: call.name, subject: Self.subject(of: call.arguments), state: .denied, startedAt: now))
            }
            finish(call.id, as: .denied, at: now)
        case .refused:
            isRefused = true
        case .finished:
            isFinished = true
            for index in steps.indices where steps[index].state == .running {
                steps[index].state = .stopped
                steps[index].duration = now.timeIntervalSince(steps[index].startedAt)
            }
        case .usage:
            break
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

    private mutating func finish(_ id: String, as state: StepState, at now: Date) {
        guard let index = steps.lastIndex(where: { $0.id == id }) else { return }
        steps[index].state = state
        steps[index].duration = now.timeIntervalSince(steps[index].startedAt)
    }

    /// Keys that usually name what a tool works on, most telling first.
    private static let subjectKeys = ["path", "command", "query", "url", "name"]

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
