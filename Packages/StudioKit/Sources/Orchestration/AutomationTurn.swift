import AgentKit
import Foundation

/// Whether an automation's run got what it looked for. Its answer goes to the Feed as done only when it did: a
/// tool that failed and never worked after in the same turn — a tracker that refused the token, a server that
/// wasn't there — leaves the answer short of what was asked, and the task waits for the user instead (the user,
/// 2026-12-16: a run that couldn't reach GitLab was marked done).
public enum AutomationTurn {
    /// Why the turn's answer needs the user, or nil when every tool it called worked in the end.
    public static func trouble(in steps: [RunTranscript.Step]) -> String? {
        trouble(steps.map { (tool: $0.tool, state: $0.state, output: $0.output) })
    }

    static func trouble(_ calls: [(tool: String, state: RunTranscript.StepState, output: String)]) -> String? {
        var failed: [(tool: String, output: String)] = []
        for call in calls where call.tool != FlagForUserTool.name {
            switch call.state {
            case .failed:
                failed.append((call.tool, call.output))
            case .done:
                // Called again and it worked: the first try's wrong arguments don't count.
                failed.removeAll { $0.tool == call.tool }
            case .running, .denied, .stopped:
                break
            }
        }
        guard let first = failed.first else { return nil }
        let line = first.output.split(whereSeparator: \.isNewline).first.map(String.init)?.trimmingCharacters(in: .whitespaces) ?? ""
        let why = line.isEmpty ? "" : ": " + String(line.prefix(200))
        let more = failed.count > 1 ? " (and \(failed.count - 1) more)" : ""
        return "\(first.tool) failed\(why)\(more)"
    }

    /// What a run is told on top of its prompt, when it can flag its answer.
    public static let flagRule = "If a tool you needed failed or something wasn't reachable, or the answer needs the user, call flag_for_user with why in one line: the answer then waits for the user instead of counting as done."
}
